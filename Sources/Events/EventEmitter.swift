import Foundation
import Darwin


/// Cached local-only recording policy. UserDefaults is consulted at launch and
/// on changes, never by the hot emission path. The full switch is defaults-only.
struct ActivityHistoryPolicy: Equatable {
    static let enabledKey = "c11.activityHistory.enabled"
    static let analyticsEnabledKey = "c11.activityHistory.analyticsEnabled"
    static let keepTextKey = "c11.activityHistory.keepText"
    static let retentionDaysKey = "c11.activityHistory.retentionDays"
    var enabled = true
    var analyticsEnabled = true
    var keepText = true
    var retentionDays = 14

    init(enabled: Bool = true, analyticsEnabled: Bool = true, keepText: Bool = true, retentionDays: Int = 14) {
        self.enabled = enabled
        self.analyticsEnabled = analyticsEnabled
        self.keepText = keepText
        self.retentionDays = [7, 14, 30].contains(retentionDays) ? retentionDays : 14
    }

    init(defaults: UserDefaults) {
        self.init(enabled: defaults.object(forKey: Self.enabledKey) as? Bool ?? true,
                  analyticsEnabled: defaults.object(forKey: Self.analyticsEnabledKey) as? Bool ?? true,
                  keepText: defaults.object(forKey: Self.keepTextKey) as? Bool ?? true,
                  retentionDays: defaults.object(forKey: Self.retentionDaysKey) as? Int ?? 14)
    }
}

/// One kernel query, off-main, for all three health fields. No panel census or
/// transcript work is performed by the app. CPU is cumulative process seconds.
enum ActivityHistoryMetrics {
    // proc_taskinfo CPU counters use Mach absolute-time ticks, whose scale is
    // architecture-dependent (125/3 ns on Apple Silicon, 1 ns on Intel).
    // Resolve once, on first off-main health query, rather than per sample.
    private static let secondsPerTick: Double = {
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 else { return .nan }
        return Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }()

    static func sample() -> [String: Any] {
        var info = proc_taskinfo()
        let size = MemoryLayout<proc_taskinfo>.size
        let read = proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, Int32(size))
        guard read == Int32(size) else { return [:] }
        return ["rss_mb": Double(info.pti_resident_size) / 1_048_576,
                "cpu_s_total": (Double(info.pti_total_user) + Double(info.pti_total_system)) * secondsPerTick,
                "threads": Int(info.pti_threadnum)]
    }
}

/// Process-wide facade for the c11 events stream (C11-163). `EventEmitter.shared`
/// is callable from **any** thread — main-actor emit sites (surface create/close,
/// workspace select, waiting edges) and off-main queues (metadata stores, the
/// mailbox dispatcher) alike. The underlying `EventLog` owns all threading, so
/// emitting is a cheap envelope build + a fire-and-forget `append`; no emit site
/// ever blocks and none needs to hop threads.
///
/// Initialize eagerly and early via `start()` (from `applicationDidFinishLaunching`,
/// on main) so the first-use state-dir resolution + `log.opened` marker land
/// before any surface-creation or metadata path can emit (amendment K). Calls
/// before `start()`, or when disabled, are silent no-ops.
final class EventEmitter {

    static let shared = EventEmitter()

    /// Canonical metadata keys that produce a `metadata.changed` event in v1.
    /// `progress` is deliberately excluded — it is the highest-frequency
    /// canonical key and would flood the stream (amendment G); it can be added
    /// later behind explicit coalescing. Matches the SPEC EVT-2 named set
    /// (status/title/description) minus progress.
    static let canonicalMetadataEventKeys: Set<String> = ["status", "title", "description"]

    /// C11-257: event payloads retain the first 256 KiB of text. The byte cap
    /// is applied before JSON serialization and never splits a UTF-8 scalar.
    static let maxRecordedTextBytes = 256 * 1024

    private let lock = NSLock()
    private var log: EventLog?
    private var instanceId: String = ""
    private var enabled = false
    private var hasOpened = false
    private var policy = ActivityHistoryPolicy()
    private var defaultsObserver: NSObjectProtocol?
    private var appActive: Bool?
    private var screenLocked: Bool?
    private var sleeping: Bool?
    // Only the synchronous early App.init getter enters this main-actor scope.
    // Remember the resulting UUIDs beyond it: their callbacks can arrive later.
    @MainActor private var transientWorkspaceConstructionDepth = 0
    private var transientWorkspaceIDs: Set<UUID> = [] // protected by lock

    private init() {}

    @MainActor
    func withTransientWorkspaceConstruction<T>(_ construct: () throws -> T) rethrows -> T {
        transientWorkspaceConstructionDepth += 1
        defer { transientWorkspaceConstructionDepth -= 1 }
        return try construct()
    }

    /// Workspace.init calls this before creating panels or emitting any edges.
    /// Enrollment also happens while recording is off, so reenable cannot turn
    /// delayed events from the same temporary graph into installed graph events.
    @MainActor
    func enrollTransientWorkspaceConstruction(_ workspace: UUID) {
        guard transientWorkspaceConstructionDepth > 0 else { return }
        lock.lock()
        transientWorkspaceIDs.insert(workspace)
        lock.unlock()
    }

    /// Native Ghostty allocation proves this graph is real, regardless of any
    /// assumptions about SwiftUI's uninstalled StateObject construction. Clear
    /// enrollment even while recording is off, before runtime-ready callbacks.
    func noteWorkspaceRuntimeSurfaceCreated(_ workspace: UUID) {
        lock.lock()
        transientWorkspaceIDs.remove(workspace)
        #if DEBUG
        assert(!transientWorkspaceIDs.contains(workspace), "A workspace with a successfully allocated terminal runtime must not remain transient")
        #endif
        lock.unlock()
    }

    // MARK: - Lifecycle

    /// Resolves the per-instance log path, mints the instance id, opens the log,
    /// and writes the `log.opened` marker. Idempotent; safe to call once on main
    /// at launch. Disabled under XCTest (host suites must not write real logs)
    /// unless a test injected a log via `startForTesting`.
    func start() {
        lock.lock()
        if enabled || log != nil {
            lock.unlock()
            return
        }
        if Self.isRunningUnderXCTest() {
            lock.unlock()
            return
        }
        lock.unlock()

        // Resolve outside the lock — StateDirectoryMigration does disk I/O.
        guard let state = try? EventLogLayout.defaultStateURL() else { return }
        let instance = EventLogLayout.makeInstanceId()
        let url = EventLogLayout.logURL(state: state, instance: instance)
        let initialPolicy = ActivityHistoryPolicy(defaults: .standard)
        let newLog = EventLog(url: url, instance: instance, policy: initialPolicy)

        lock.lock()
        guard log == nil else { lock.unlock(); return }
        log = newLog
        instanceId = instance
        policy = initialPolicy
        enabled = policy.enabled
        hasOpened = initialPolicy.enabled
        lock.unlock()

        // open also performs the silent retention checkpoint when disabled.
        newLog.open()
        if initialPolicy.enabled {
            emit(.logPolicy, payload: Self.policyPayload(initialPolicy))
        }
        newLog.startSampling { [weak self] in self?.sampleEnvelope() }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in self?.reloadPolicy() }
    }

    /// Test seam: install a caller-provided log + instance and enable emission.
    func startForTesting(log: EventLog, instance: String, policy: ActivityHistoryPolicy = ActivityHistoryPolicy(), opened: Bool = true) {
        lock.lock()
        self.log = log
        self.instanceId = instance
        self.enabled = policy.enabled
        self.policy = policy
        self.hasOpened = opened
        self.appActive = nil
        self.screenLocked = nil
        self.sleeping = nil
        lock.unlock()
    }

    /// Test seam: tear down so the next `startForTesting` starts clean.
    func resetForTesting() {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        defaultsObserver = nil
        currentLog()?.stopSampling()
        lock.lock()
        appActive = nil
        screenLocked = nil
        sleeping = nil
        policy = ActivityHistoryPolicy()
        log = nil
        instanceId = ""
        enabled = false
        hasOpened = false
        transientWorkspaceIDs.removeAll()
        lock.unlock()
    }

    /// Instance id of the log this process is writing, or nil before `start()`
    /// and whenever recording is off. Feed watch binds to this id, not newest-mtime.
    func currentInstance() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard enabled, !instanceId.isEmpty else { return nil }
        return instanceId
    }

    /// Whether emits currently reach a log (false before `start()`, when
    /// disabled, and under XCTest without an injected log).
    var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled && log != nil
    }

    var keepText: Bool {
        lock.lock()
        defer { lock.unlock() }
        return policy.keepText
    }

    /// Flush the underlying log (tests / shutdown).
    func flush() {
        currentLog()?.flush()
    }

    func confirmedDrainDeliveryIDs(_ ids: Set<String>) -> Set<String> {
        currentLog()?.confirmedDrainDeliveryIDs(ids) ?? []
    }

    func reloadPolicy(defaults: UserDefaults = .standard) {
        updatePolicy(ActivityHistoryPolicy(defaults: defaults))
    }

    private static func policyPayload(_ policy: ActivityHistoryPolicy) -> [String: Any] {
        ["enabled": policy.enabled, "analytics_enabled": policy.analyticsEnabled,
         "keep_text": policy.keepText, "retention_days": policy.retentionDays]
    }

    func updatePolicy(_ newPolicy: ActivityHistoryPolicy) {
        lock.lock()
        let previous = policy
        guard previous != newPolicy else { lock.unlock(); return }
        let target = log
        // Enqueue a final coverage marker while recording is still enabled.
        if previous.enabled && !newPolicy.enabled, let target {
            target.append(EventEnvelope(type: .logPolicy, instance: instanceId, ts: Date(), payload: Self.policyPayload(newPolicy)))
        }
        target?.updatePolicy(newPolicy)
        policy = newPolicy
        enabled = newPolicy.enabled && target != nil
        if newPolicy.enabled, let target {
            if !hasOpened {
                target.open()
                hasOpened = true
            }
            target.append(EventEnvelope(type: .logPolicy, instance: instanceId, ts: Date(), payload: Self.policyPayload(newPolicy)))
        }
        let resume = newPolicy.enabled && newPolicy.analyticsEnabled && (!previous.enabled || !previous.analyticsEnabled)
        let active = appActive, locked = screenLocked, asleep = sleeping
        lock.unlock()
        // C11H-320: fleet's in-memory final messages follow the switch at once.
        if previous.keepText && !newPolicy.keepText { AgentReportStore.shared.scrubText() }
        if resume {
            if let active { emit(active ? .appActivated : .appDeactivated, payload: ["snapshot": true]) }
            if let locked { emit(locked ? .screenLocked : .screenUnlocked, payload: ["snapshot": true]) }
            if let asleep { emit(asleep ? .systemSleep : .systemWake, payload: ["snapshot": true]) }
        }
    }

    /// Notification callbacks already run on main. Cache the tiny state here;
    /// the watchdog reads it without querying AppKit while main is stalled.
    func observePresence(appActive: Bool? = nil, screenLocked: Bool? = nil, sleeping: Bool? = nil, snapshot: Bool = false) {
        lock.lock()
        var edges: [EventEnvelope.EventType] = []
        if let appActive, self.appActive != appActive {
            self.appActive = appActive
            edges.append(appActive ? .appActivated : .appDeactivated)
        }
        if let screenLocked, self.screenLocked != screenLocked {
            self.screenLocked = screenLocked
            edges.append(screenLocked ? .screenLocked : .screenUnlocked)
        }
        if let sleeping, self.sleeping != sleeping {
            self.sleeping = sleeping
            edges.append(sleeping ? .systemSleep : .systemWake)
        }
        let target = log
        lock.unlock()
        if let sleeping { target?.setSamplingAsleep(sleeping) }
        for edge in edges { emit(edge, payload: snapshot ? ["snapshot": true] : [:]) }
    }

    func emitWorkspaceCreated(workspace: UUID, title: String, rootDirectory: String?) {
        emit(.workspaceCreated, workspace: workspace, payload: ["title": title, "root_directory": rootDirectory ?? NSNull()])
    }

    func emitWorkspaceRenamed(workspace: UUID, title: String, prior: String) {
        guard title != prior else { return }
        emit(.workspaceRenamed, workspace: workspace, payload: ["title": title, "prior": prior])
    }

    /// One helper balances every remaining panel before the workspace edge.
    /// Callers clear their baseline first so repeated teardown is idempotent.
    func emitWorkspaceClosed(workspace: UUID, title: String, remainingPanels: Set<UUID>) {
        for panel in remainingPanels.sorted(by: { $0.uuidString < $1.uuidString }) {
            emitSurfaceClosed(workspace: workspace, surface: panel)
        }
        emit(.workspaceClosed, workspace: workspace, payload: ["title": title])
    }

    func shutdown() {
        currentLog()?.finishSampling { [weak self] in self?.sampleEnvelope(shutdown: true) }
    }

    private func sampleEnvelope(shutdown: Bool = false) -> EventEnvelope? {
        lock.lock()
        guard enabled, policy.analyticsEnabled else { lock.unlock(); return nil }
        let instance = instanceId
        lock.unlock()
        var payload = ActivityHistoryMetrics.sample()
        if shutdown { payload["shutdown"] = true }
        return EventEnvelope(type: .instanceSample, instance: instance, ts: Date(), payload: payload)
    }

    // MARK: - Emit helpers

    func emitPanelCreated(
        workspace: UUID,
        panel: UUID,
        kind: String,
        title: String? = nil,
        parentPanelId: UUID? = nil,
        origin: PanelOrigin = .unknown,
        originDetail: String? = nil
    ) {
        var payload: [String: Any] = ["kind": kind]
        if let title { payload["title"] = title }
        if let parentPanelId {
            payload["parent_panel_id"] = parentPanelId.uuidString
        } else {
            payload["parent_panel_id"] = NSNull()
        }
        payload["origin"] = origin.rawValue
        payload["origin_detail"] = originDetail ?? NSNull()
        emit(.surfaceCreated, workspace: workspace, surface: panel, payload: payload)
    }

    func emitSurfaceClosed(workspace: UUID, surface: UUID) {
        emit(.surfaceClosed, workspace: workspace, surface: surface)
    }

    func emitFlashRequested(_ request: FocusFlashRequest) {
        guard request.recordsEvents else { return }
        emit(.flashRequested, workspace: request.workspaceId, surface: request.panelId, payload: [
            "request_id": request.id.uuidString,
            "source": request.source,
            "requested_at_ms": request.time.wall.timeIntervalSince1970 * 1_000
        ])
    }

    func emitFlashDrawn(_ request: FocusFlashRequest, channel: String) {
        guard request.recordsEvents else { return }
        let drawn = FlashRequestTime()
        emit(.flashDrawn, workspace: request.workspaceId, surface: request.panelId, payload: [
            "request_id": request.id.uuidString,
            "source": request.source,
            "channel": channel,
            "requested_at_ms": request.time.wall.timeIntervalSince1970 * 1_000,
            "drawn_at_ms": drawn.wall.timeIntervalSince1970 * 1_000,
            "latency_ms": max(0, drawn.uptime - request.time.uptime) * 1_000
        ])
    }

    /// C11-527: an area split in two. Frames are window points, origin top-left
    /// (Bonsplit's global layout space), so a stray divider's x in a field capture
    /// can be matched to the split that drew it.
    func emitAreaSplit(
        workspace: UUID,
        area: UUID,
        originalArea: UUID,
        orientation: String,
        containerFrame: [String: Double]?,
        frame: [String: Double]?,
        originalFrame: [String: Double]?
    ) {
        var payload: [String: Any] = [
            "original_area_id": originalArea.uuidString,
            "orientation": orientation,
        ]
        payload["container_frame"] = containerFrame ?? NSNull()
        payload["frame"] = frame ?? NSNull()
        payload["original_frame"] = originalFrame ?? NSNull()
        emit(.areaSplit, workspace: workspace, pane: area, payload: payload)
    }

    /// C11-527: an area closed. `last_frame` is its last known frame in window
    /// points (null when no layout was ever reported for it).
    func emitAreaClosed(workspace: UUID, area: UUID, lastFrame: [String: Double]?) {
        emit(.areaClosed, workspace: workspace, pane: area, payload: ["last_frame": lastFrame ?? NSNull()])
    }

    func emitWorkspaceReordered(windowId: UUID?, workspaceIds: [UUID]) {
        var payload: [String: Any] = ["final_workspace_ids": workspaceIds.map(\.uuidString)]
        if let windowId { payload["window_id"] = windowId.uuidString }
        emit(.workspaceReordered, payload: payload)
    }

    /// c11 (C11H-197): the set of displays, their arrangement, resolution or
    /// visible frames changed. `displays` is the full `display.list` shape.
    func emitDisplayChanged(displays: [[String: Any]], added: [String], removed: [String]) {
        emit(.displayChanged, payload: ["displays": displays, "added": added, "removed": removed])
    }

    /// c11 (C11H-197): a main window settled in a new frame or on a new display.
    /// `source` is `socket` for `window.move`, else `app` (the operator, macOS).
    func emitWindowMoved(windowId: UUID, payload: [String: Any]) {
        var body = payload
        body["window_id"] = windowId.uuidString
        emit(.windowMoved, payload: body)
    }

    /// c11 (C11H-235): a signal c11 did not send ended a local terminal's
    /// root. One per ended terminal and panel, from whichever path found the
    /// end: `live` (its attachment saw it), `hidden` (a panel whose terminal
    /// was never attached this launch) or `launch` (found ended at startup).
    @discardableResult
    func emitTerminalEndedBySignal(workspace: UUID, panel: UUID, payload: [String: Any]) -> Bool {
        emit(.terminalEndedBySignal, workspace: workspace, surface: panel, payload: payload)
    }

    /// c11 (C11H-235): several kept outside-signal ends together, the one
    /// alarm for them (its flag is the one system notification).
    @discardableResult
    func emitTerminalMassSignalEnd(payload: [String: Any]) -> Bool {
        emit(.terminalMassSignalEnd, payload: payload)
    }

    func emitWorkspaceSelected(previous: UUID?, selected: UUID, cause: String = "menu", method: String? = nil, callerPanelId: UUID? = nil) {
        var payload: [String: Any] = [:]
        if let previous { payload["previous"] = previous.uuidString }
        payload["cause"] = cause
        if let method {
            payload["method"] = method
            payload[EventEnvelope.PayloadKey.callerPanelId] = callerPanelId?.uuidString ?? NSNull()
        }
        emit(.workspaceSelected, workspace: selected, payload: payload)
    }

    func emitWorkspaceSwitchBlocked(target: UUID, method: String, callerPanelId: UUID?) {
        emit(.workspaceSwitchBlocked, workspace: target, payload: [
            "target": target.uuidString, "method": method,
            EventEnvelope.PayloadKey.callerPanelId: callerPanelId?.uuidString ?? NSNull()
        ])
    }

    /// `scope` is "surface" or "pane" (callers' v1 spelling); it is written as
    /// the v2 "panel" / "area". `source` is the `MetadataSource` raw
    /// value stringified by the caller (the pure envelope never names the enum).
    /// `prior` is optional — the surface store does not retain it for free.
    func emitMetadataChanged(
        scope: String,
        workspace: UUID,
        surface: UUID,
        key: String,
        value: Any?,
        prior: Any?,
        source: String
    ) {
        var payload: [String: Any] = [
            EventEnvelope.PayloadKey.scope: EventEnvelope.canonicalScope(scope),
            "key": key,
            "source": source,
        ]
        if let value, JSONSerialization.isValidJSONObject([value]) || value is String || value is NSNumber {
            payload["value"] = value
        }
        if let prior, JSONSerialization.isValidJSONObject([prior]) || prior is String || prior is NSNumber {
            payload["prior"] = prior
        }
        emit(.metadataChanged, workspace: workspace, surface: surface, payload: payload)
    }

    /// C11-586: why c11 itself moved one of a panel's mailbox identity keys.
    enum MailboxIdentityReason: String {
        /// Another panel set the same `mailbox.address`; the newest claim holds it.
        case addressTaken = "mailbox_address_taken"
        /// Recovery did not resume the panel's conversation; the keys are held with it.
        case resumeSkipped = "mailbox_resume_skipped"
        /// Another agent process took the panel; the keys are held with the previous agent's conversation.
        case newAgent = "mailbox_new_agent"
        /// The conversation the keys were held for reported in its panel again.
        case conversationReturned = "mailbox_conversation_returned"
    }

    /// One `metadata.changed` per key c11 moved, so the log says which panel
    /// stopped or started answering to what, and why. `otherPanel` is the
    /// panel that took the address.
    func emitMailboxIdentityMoved(workspace: UUID, surface: UUID, key: String, value: String?, prior: String?,
                                  reason: MailboxIdentityReason, otherPanel: UUID? = nil, conversationId: String? = nil) {
        var payload: [String: Any] = [
            EventEnvelope.PayloadKey.scope: EventEnvelope.canonicalScope("surface"),
            "key": key,
            "source": MetadataSource.derived.rawValue,
            "reason": reason.rawValue,
        ]
        if let value { payload["value"] = value }
        if let prior { payload["prior"] = prior }
        if let otherPanel { payload["by_panel_id"] = otherPanel.uuidString }
        if let conversationId { payload["conversation_id"] = conversationId }
        emit(.metadataChanged, workspace: workspace, surface: surface, payload: payload)
    }

    /// Workspace changes include key names for opaque JSON, not copies of
    /// arbitrary agent payloads in activity history. Canonical display values
    /// are bounded by their write validators. There is no synthetic panel ID.
    func emitWorkspaceMetadataChanged(
        workspace: UUID,
        changedKeys: [String],
        removedKeys: [String],
        source: String,
        revision: UInt64,
        current: [String: Any],
        prior: [String: Any]
    ) {
        let canonical = WorkspaceMetadataKey.canonical
        let changed = Set(changedKeys).union(removedKeys)
        func recorded(_ values: [String: Any]) -> [String: Any] {
            values.filter {
                guard canonical.contains($0.key), changed.contains($0.key),
                      let normalized = try? WorkspaceMetadataValidator.normalizedValue(key: $0.key, value: $0.value) else { return false }
                // Validate the bytes actually recorded, not only a trimmed
                // identity; old snapshots may contain unbounded padding.
                return $0.key != WorkspaceMetadataKey.captain
                    || ($0.value as? String) == (normalized as? String)
            }
        }
        // Legacy snapshot migration preserves even formerly unbounded strings;
        // those stay readable from metadata without bypassing event value caps.
        let values = recorded(current)
        let oldValues = recorded(prior)
        emit(.metadataChanged, workspace: workspace, payload: [
            EventEnvelope.PayloadKey.scope: "workspace",
            "changed_keys": changedKeys.sorted(),
            "removed_keys": removedKeys.sorted(),
            "source": source,
            "revision": revision,
            "values": values,
            "prior": oldValues,
        ])
    }

    /// The same record for a workspace group's object. A group is not a
    /// workspace, so the envelope carries no workspace ID; `group_id` names it.
    func emitWorkspaceGroupMetadataChanged(
        group: UUID,
        changedKeys: [String],
        removedKeys: [String],
        source: String,
        revision: UInt64,
        current: [String: Any],
        prior: [String: Any]
    ) {
        let payload = Self.workspaceGroupMetadataPayload(group: group, changedKeys: changedKeys,
            removedKeys: removedKeys, source: source, revision: revision, current: current, prior: prior)
        emit(.metadataChanged, payload: payload)
    }

    static func workspaceGroupMetadataPayload(
        group: UUID, changedKeys: [String], removedKeys: [String], source: String,
        revision: UInt64, current: [String: Any], prior: [String: Any]
    ) -> [String: Any] {
        let canonical = WorkspaceMetadataKey.canonical
        let changed = Set(changedKeys).union(removedKeys)
        func recorded(_ values: [String: Any]) -> [String: Any] {
            values.filter {
                guard canonical.contains($0.key), changed.contains($0.key),
                      let normalized = try? WorkspaceMetadataValidator.normalizedValue(key: $0.key, value: $0.value) else { return false }
                return $0.key != WorkspaceMetadataKey.captain
                    || ($0.value as? String) == (normalized as? String)
            }
        }
        return [
            EventEnvelope.PayloadKey.scope: "workspace_group",
            "group_id": group.uuidString,
            "changed_keys": changedKeys.sorted(),
            "removed_keys": removedKeys.sorted(),
            "source": source,
            "revision": revision,
            "values": recorded(current),
            "prior": recorded(prior),
        ]
    }

    func emitWaiting(entered: Bool, workspace workspaceId: UUID, surface: UUID?) {
        emit(entered ? .waitingEntered : .waitingLeft, workspace: workspaceId, surface: surface)
    }

    /// The journal builds the payload with a `tab` key; v2 writes it as `panel`.
    func emitLifecycleChanged(workspace: UUID, panel: UUID, payload: [String: Any]) {
        var payload = payload
        if let legacy = payload.removeValue(forKey: EventEnvelope.PayloadKey.legacyTab),
           payload[EventEnvelope.PayloadKey.panel] == nil {
            payload[EventEnvelope.PayloadKey.panel] = legacy
        }
        emit(.lifecycleChanged, workspace: workspace, surface: panel, payload: payload)
    }

    func emitFlagRaised(
        workspace: UUID,
        surface: UUID,
        reason: String,
        kind: PanelFlagKind? = nil,
        callerPanelId: UUID?,
        by actor: PanelAttentionActor
    ) {
        var payload: [String: Any] = [
            "reason": reason,
            // C11-337: v2 writes only `caller_panel_id`; readers accept the
            // v1 `caller_tab_id` / `caller_surface_id` via `EventEnvelope.callerPanelId`.
            EventEnvelope.PayloadKey.callerPanelId: callerPanelId?.uuidString ?? NSNull(),
            "by": actor.rawValue,
        ]
        // Omit the key for generic flags so old generic events retain their
        // original shape. Named events carry an immutable display snapshot.
        if let kind {
            payload["kind"] = kind.jsonObject
        }
        emit(
            .flagRaised,
            workspace: workspace,
            surface: surface,
            payload: payload
        )
    }

    /// C11H-246: one record per flag notification change. The payload is
    /// built by `FlagNotificationRecord` (action, cause, identifier, level,
    /// sound, source_host); it carries no reason text.
    func emitNotificationFlag(workspace: UUID?, surface: UUID?, payload: [String: Any]) {
        emit(.notificationFlag, workspace: workspace, surface: surface, payload: payload)
    }

    /// C11H-319: a routine system notification, built by
    /// `RoutineNotificationRecord` (action, channel, identifier, sound
    /// fields); it carries no title or body.
    func emitNotificationRoutine(workspace: UUID?, surface: UUID?, payload: [String: Any]) {
        emit(.notificationRoutine, workspace: workspace, surface: surface, payload: payload)
    }

    func emitFlagLowered(
        workspace: UUID,
        surface: UUID,
        by actor: PanelAttentionActor,
        answer: String? = nil,
        cause: PanelFlagLowerCause? = nil
    ) {
        emit(
            .flagLowered,
            workspace: workspace,
            surface: surface,
            payload: Self.flagLoweredPayload(by: actor, answer: answer, cause: cause)
        )
    }

    /// `cause` appears only when c11 lowered the flag on its own (C11H-330),
    /// so an operator's or agent's lower keeps its existing shape.
    static func flagLoweredPayload(
        by actor: PanelAttentionActor,
        answer: String?,
        cause: PanelFlagLowerCause?
    ) -> [String: Any] {
        var payload: [String: Any] = ["by": actor.rawValue]
        if let answer { payload["answer"] = answer }
        if let cause { payload["cause"] = cause.rawValue }
        return payload
    }

    func emitFlagSuppressed(
        workspace: UUID,
        surface: UUID,
        delegatedBy ownerPanelId: UUID? = nil,
        priorDelegatedBy priorOwnerPanelId: UUID? = nil,
        by actor: PanelAttentionActor
    ) {
        var payload: [String: Any] = ["by": actor.rawValue]
        if let ownerPanelId { payload["delegated_by"] = ownerPanelId.uuidString }
        if let priorOwnerPanelId { payload["prior_delegated_by"] = priorOwnerPanelId.uuidString }
        emit(.flagSuppressed, workspace: workspace, surface: surface, payload: payload)
    }

    func emitFlagUnsuppressed(
        workspace: UUID,
        surface: UUID,
        delegatedBy ownerPanelId: UUID? = nil,
        by actor: PanelAttentionActor
    ) {
        var payload: [String: Any] = ["by": actor.rawValue]
        if let ownerPanelId { payload["delegated_by"] = ownerPanelId.uuidString }
        emit(.flagUnsuppressed, workspace: workspace, surface: surface, payload: payload)
    }

    /// Structural ask open. The payload must not carry prompt text.
    @discardableResult
    func emitAskOpened(workspace: UUID?, surface: UUID, payload: [String: Any]) -> Bool {
        emit(.askOpened, workspace: workspace, surface: surface, payload: payload)
    }

    /// Structural ask close. `resolution` may be null. The payload must not carry prompt text.
    @discardableResult
    func emitAskClosed(workspace: UUID?, surface: UUID, payload: [String: Any]) -> Bool {
        emit(.askClosed, workspace: workspace, surface: surface, payload: payload)
    }

    /// C11-257 C1: build the stable payload for a successful socket send. This
    /// is intentionally pure so the truncation and null-attribution contract
    /// can be exercised without constructing a workspace or terminal.
    static func panelInputPayload(
        callerPanelId: UUID?,
        callerTitle: String?,
        targetTitle: String,
        kind: String,
        text: String,
        submitted: Bool,
        queued: Bool = false
    ) -> [String: Any] {
        let recorded = recordedText(text)
        var payload: [String: Any] = [
            EventEnvelope.PayloadKey.callerPanelId: callerPanelId?.uuidString ?? NSNull(),
            "caller_title": callerTitle ?? NSNull(),
            "target_title": targetTitle,
            "kind": kind,
            "text": recorded.value,
            "bytes": recorded.bytes,
            "submitted": submitted,
        ]
        if recorded.truncated {
            payload["truncated"] = true
        }
        if queued {
            payload["queued"] = true
        }
        return payload
    }

    @discardableResult
    func emitPanelInputSent(
        workspace: UUID,
        surface: UUID,
        callerPanelId: UUID?,
        callerTitle: String?,
        targetTitle: String,
        kind: String,
        text: String,
        submitted: Bool,
        queued: Bool = false
    ) -> Bool {
        emit(
            .panelInputSent,
            workspace: workspace,
            surface: surface,
            payload: Self.panelInputPayload(
                callerPanelId: callerPanelId,
                callerTitle: callerTitle,
                targetTitle: targetTitle,
                kind: kind,
                text: text,
                submitted: submitted,
                queued: queued
            )
        )
    }

    @discardableResult
    func emitMailboxAccepted(
        workspace: UUID,
        id: String,
        from: String,
        to: String?,
        body: String = "",
        bodyRef: String? = nil,
        topic: String?,
        replyTo: String? = nil,
        inReplyTo: String? = nil,
        urgent: Bool? = nil,
        textRecorded: Bool? = nil,
        relayMachine: String? = nil
    ) -> Bool {
        let recordedBody = Self.recordedText(body)
        var payload: [String: Any] = ["id": id, "from": from, "body": recordedBody.value, "bytes": recordedBody.bytes]
        // C11H-360: the linked machine relayed mail came from, so history
        // names it even when no envelope copy is left (`via` is the
        // delivery route in `mailbox.delivered`).
        if let relayMachine { payload["relay_machine"] = relayMachine }
        if let to { payload["to"] = to }
        if let bodyRef { payload["body_ref"] = bodyRef }
        if let topic { payload["topic"] = topic }
        if let replyTo { payload["reply_to"] = replyTo }
        if let inReplyTo { payload["in_reply_to"] = inReplyTo }
        if let urgent { payload["urgent"] = urgent }
        if recordedBody.truncated {
            payload["truncated"] = true
        }
        if let textRecorded { payload["text_recorded"] = textRecorded }
        var actualTextRecorded = keepText && (textRecorded ?? true)
        emit(.mailboxAccepted, workspace: workspace, payload: payload, textDecision: { actualTextRecorded = $0 && (textRecorded ?? true) })
        return actualTextRecorded
    }

    func emitMailboxNativeUnconfirmed(workspace: UUID, diagnostic: MailboxNativeDoorbell.FailureDiagnostic) {
        emit(.mailboxNativeUnconfirmed, workspace: workspace, surface: diagnostic.panelID, payload: diagnostic.payload)
    }

    func emitMailboxDelivered(
        workspace: UUID,
        id: String,
        recipient: String,
        surface: UUID?,
        via: String = "inbox",
        senderPanel: UUID? = nil
    ) {
        // C11-397: every delivery, push and drain passes here; the subtitle
        // bar's mailbox cell recounts the recipient's inbox.
        MailboxBadgeStore.inboxChanged(workspaceId: workspace, panelId: surface)
        var payload: [String: Any] = ["id": id, "recipient": recipient, "via": via]
        // The dispatcher's sender stamp, decided before the copy; the
        // messages page names the sending panel from it.
        if let senderPanel { payload["sender_panel_id"] = senderPanel.uuidString }
        emit(
            .mailboxDelivered,
            workspace: workspace,
            surface: surface,
            payload: payload
        )
    }

    /// TEL seam (C11-162): the derived working/idle activity state. If TEL's
    /// derived-liveness signal has not landed, this stays an unused stub call
    /// site that TEL wires later — the event type ships now so consumers can key
    /// on it. `state` is "working" or "idle".
    func emitDerivedLiveness(workspace: UUID, surface: UUID, state: String) {
        emit(
            .livenessDerived,
            workspace: workspace,
            surface: surface,
            payload: ["state": state]
        )
    }

    /// Records the recovery policy selected for this launch before any
    /// per-surface decisions are evaluated. Returns false when the event log
    /// has not started yet so AppDelegate can retry after launch setup.
    @discardableResult
    func emitConversationResumeMode(_ mode: ResumeRecoveryMode) -> Bool {
        emit(.conversationResumeMode, payload: ["mode": mode.rawValue])
    }

    /// C11-568: once per launch that followed an earlier run. Carries that
    /// run's short refs (`old_ref` to `id`) so a watcher holding a short ref
    /// across the restart can find the same object by UUID.
    @discardableResult
    func emitRelaunched(
        priorShutdown: ShutdownSentinel.PriorShutdown,
        restartedAt: Date,
        record: RelaunchRecord?
    ) -> Bool {
        emit(.appRelaunched, payload: Self.relaunchedPayload(
            priorShutdown: priorShutdown,
            restartedAt: restartedAt,
            record: record
        ))
    }

    static func relaunchedPayload(
        priorShutdown: ShutdownSentinel.PriorShutdown,
        restartedAt: Date,
        record: RelaunchRecord?
    ) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let prior: String
        switch priorShutdown {
        case .clean: prior = "clean"
        case .dirty: prior = "dirty"
        case .missing, .unreadable, .invalid: prior = "unknown"
        }
        var refs: [String: Any] = [:]
        for kind in RelaunchRecord.refKinds {
            refs[kind] = (record?.refs[kind] ?? []).map { ["old_ref": $0.ref, "id": $0.id] }
        }
        let priorLaunchedAt: Any = record.map {
            iso.string(from: Date(timeIntervalSince1970: $0.runLaunchedAt)) as Any
        } ?? NSNull()
        return [
            "prior_shutdown": prior,
            "prior_launched_at": priorLaunchedAt,
            "restarted_at": iso.string(from: restartedAt),
            "record": record?.reason.rawValue ?? NSNull(),
            "refs": refs,
        ]
    }

    /// One durable outcome for each restored agent candidate. The command
    /// itself is intentionally excluded: the kind + exact conversation id
    /// identify the target without duplicating shell text in diagnostics.
    @discardableResult
    func emitConversationResumeDecision(
        workspace: UUID,
        surface: UUID,
        kind: String,
        conversationId: String?,
        mode: ResumeRecoveryMode,
        decision: ResumeDecision
    ) -> Bool {
        var payload: [String: Any] = [
            "kind": kind,
            "conversation_id": conversationId ?? NSNull(),
            "mode": mode.rawValue,
        ]
        switch decision {
        case .command:
            payload["decision"] = "command"
            payload["skip_code"] = NSNull()
        case .skip(let code, let reason):
            payload["decision"] = "skip"
            payload["skip_code"] = code.rawValue
            payload["reason"] = reason
        }
        return emit(
            .conversationResumeDecision,
            workspace: workspace,
            surface: surface,
            payload: payload
        )
    }

    /// C11H-98: a resume was refused before any decision because an agent is
    /// still running in the panel's terminal (hc reports it in the
    /// foreground). Its own event, so a log shows the refusal and not only the
    /// absence of a decision. `stage` is where the check ran: `plan`,
    /// `scrape`, `hc-restore`, `hc-recovery`, `submit` or `cli`.
    @discardableResult
    func emitConversationResumeRefused(
        workspace: UUID,
        surface: UUID,
        agentKind: String,
        conversationKind: String?,
        conversationId: String?,
        stage: String
    ) -> Bool {
        emit(
            .conversationResumeRefused,
            workspace: workspace,
            surface: surface,
            payload: [
                "reason_code": "live-agent",
                "agent_kind": agentKind,
                "kind": conversationKind ?? NSNull(),
                "conversation_id": conversationId ?? NSNull(),
                "stage": stage,
            ]
        )
    }

    /// One per launch, when the startup conversation audit has finished every
    /// phase (C11-468). Durations are milliseconds.
    @discardableResult
    func emitConversationStartupAudit(_ report: StartupConversationAuditReport) -> Bool {
        emit(.conversationStartupAudit, payload: [
            "mode": report.mode.rawValue,
            "outcome": report.outcome,
            "seed_ms": report.seedMs,
            "markers_ms": report.markersMs,
            "classify_ms": report.classifyMs,
            "collect_ms_by_kind": report.collectMsByKind,
            "commit_ms_by_kind": report.commitMsByKind,
            "total_ms": report.totalMs,
            "main_seed_wait_ms": report.mainSeedWaitMs ?? NSNull(),
            "panels_by_tier": report.panelsByTier,
            "scrape_dependent_panels": report.scrapeDependentPanels,
            "scrape_failures_by_kind": report.scrapeFailuresByKind,
        ])
    }

    /// A run of same-fingerprint main-thread stalls the watchdog judged to be
    /// the leading edge of a wedge (C11-221). Process-level, so it carries no
    /// subject refs. Emitted from the watchdog thread; `emit` is any-thread.
    @discardableResult
    func emitHangPrecursor(
        cause: String,
        culprit: String?,
        count: Int,
        windowMs: Int,
        spanMs: Int,
        durationsMs: [Int],
        fingerprint: [String]
    ) -> Bool {
        lock.lock()
        let includeContext = enabled && policy.analyticsEnabled
        let active: Any = appActive.map { $0 as Any } ?? NSNull()
        let locked: Any = screenLocked.map { $0 as Any } ?? NSNull()
        lock.unlock()
        var payload: [String: Any] = [
            "cause": cause,
            "culprit": culprit ?? NSNull(),
            "count": count,
            "window_ms": windowMs,
            "span_ms": spanMs,
            "durations_ms": durationsMs,
            "fingerprint": fingerprint,
        ]
        if includeContext {
            payload["app_active"] = active
            payload["screen_locked"] = locked
        }
        return emit(.hangPrecursor, payload: payload)
    }

    /// C11H-238: one ended main-thread stall. Emitted from the hang
    /// monitor's watchdog thread; `emit` is any-thread and never waits on main.
    @discardableResult
    func emitMainStall(_ stall: MainThreadStall) -> Bool {
        emit(.mainStall, payload: stall.payload)
    }

    // MARK: - Core

    func emitSupervisor(_ type: EventEnvelope.EventType, workspace: UUID, panel: UUID, payload: [String: Any]) {
        guard EventEnvelope.supervisorTypes.contains(type.rawValue) else { return }
        emit(type, workspace: workspace, surface: panel, payload: payload)
    }

    /// C11H-320 PR 3: one agent edge (`agent.blocked` …). Codes and times only.
    func emitAgent(_ type: EventEnvelope.EventType, workspace: UUID, panel: UUID, payload: [String: Any]) {
        guard EventEnvelope.agentTypes.contains(type.rawValue) else { return }
        emit(type, workspace: workspace, surface: panel, payload: payload)
    }

    @discardableResult
    private func emit(
        _ type: EventEnvelope.EventType,
        workspace: UUID? = nil,
        surface: UUID? = nil,
        pane: UUID? = nil,
        payload: @autoclosure () -> [String: Any] = [:],
        textDecision: ((Bool) -> Void)? = nil
    ) -> Bool {
        // Capture ts + snapshot the log under the lock; build + append outside.
        lock.lock()
        let keepText = policy.keepText
        guard enabled, let log, policy.analyticsEnabled || !Self.analyticsTypes.contains(type) else {
            lock.unlock()
            textDecision?(keepText)
            return false
        }
        let instance = instanceId
        // Reuse the UUID and existing lock; nil subjects/empty enrollment skip
        // the lookup. Normal events add no formatting, dictionary or I/O work.
        let transient: Bool
        if let workspace, !transientWorkspaceIDs.isEmpty {
            transient = transientWorkspaceIDs.contains(workspace)
        } else {
            transient = false
        }
        lock.unlock()
        var recordedPayload = payload()
        if transient { recordedPayload["transient"] = true }
        let recordText = keepText && (recordedPayload["text_recorded"] as? Bool ?? true)
        textDecision?(recordText)
        if type == .mailboxAccepted { recordedPayload["text_recorded"] = recordText }
        if !recordText {
            if type == .panelInputSent, let text = recordedPayload.removeValue(forKey: "text") as? String {
                if recordedPayload["bytes"] == nil { recordedPayload["bytes"] = text.utf8.count }
                recordedPayload["text_recorded"] = false
                recordedPayload.removeValue(forKey: "truncated")
            } else if type == .mailboxAccepted {
                let body = recordedPayload.removeValue(forKey: "body") as? String ?? ""
                if recordedPayload["bytes"] == nil { recordedPayload["bytes"] = body.utf8.count }
                recordedPayload["text_recorded"] = false
                recordedPayload.removeValue(forKey: "body_ref")
                recordedPayload.removeValue(forKey: "truncated")
            } else if type == .flagLowered, let answer = recordedPayload.removeValue(forKey: "answer") as? String {
                recordedPayload["answer_bytes"] = answer.utf8.count
                recordedPayload["text_recorded"] = false
            }
        }

        let envelope = EventEnvelope(
            type: type,
            instance: instance,
            ts: Date(),
            workspace: workspace?.uuidString,
            surface: surface?.uuidString,
            pane: pane?.uuidString,
            payload: recordedPayload
        )
        log.append(envelope)
        return true
    }

    private static let analyticsTypes: Set<EventEnvelope.EventType> = [
        .appActivated, .appDeactivated, .screenLocked, .screenUnlocked,
        .systemSleep, .systemWake, .workspaceCreated, .workspaceRenamed,
        .workspaceClosed, .instanceSample,
    ]

    private func currentLog() -> EventLog? {
        lock.lock()
        defer { lock.unlock() }
        return log
    }

    private static func recordedText(_ text: String) -> (value: String, bytes: Int, truncated: Bool) {
        let byteCount = text.utf8.count
        guard byteCount > maxRecordedTextBytes else {
            return (text, byteCount, false)
        }
        let utf8 = Array(text.utf8)

        var end = maxRecordedTextBytes
        while end > 0, end < utf8.count, (utf8[end] & 0xC0) == 0x80 {
            end -= 1
        }
        return (
            String(decoding: utf8.prefix(end), as: UTF8.self),
            byteCount,
            true
        )
    }

    // MARK: - Test detection

    private static func isRunningUnderXCTest() -> Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil { return true }
        if env["XCTestBundlePath"] != nil { return true }
        if env["XCTestSessionIdentifier"] != nil { return true }
        return false
    }
}
