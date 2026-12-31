import Foundation

/// Bridges immutable target facts and the existing exact conversation identity to disk.
/// The socket worker waits for storage, never for the main actor or a UI repaint.
final class JournalCoordinator: @unchecked Sendable {
    static let shared = JournalCoordinator()
    private let lock = NSLock()
    private let startupQueue = DispatchQueue(label: "com.stage11.c11.journal-startup", qos: .utility)
    private var owners: [UUID: JournalOwner] = [:]
    /// Terminal-scoped observation identity for remote OSC facts. These never
    /// enter ConversationStore and can never authorize provider resume.
    private var hcStatusOwners: [UUID: JournalOwner] = [:]
    private var targets: [UUID: UUID] = [:]
    private var snapshots: [UUID: JournalSnapshot] = [:]
    private var turnStartedMs: [UUID: Int64] = [:]
    private var lastTurnEnds: [UUID: (sequence: Int64, ms: Int64)] = [:]
    private var openAsks: [UUID: JournalOpenAsk] = [:]
    /// Sessions whose owner recovery a real ref refused, per panel (C11-580).
    private var ownerRecoveryRefusals: [UUID: Set<String>] = [:]
    private var responseGate = OperatorResponseGate()
    private var store: JournalStore?
    private var storageError: JournalError?
    private var started = false
    private var seedReady = false
    private var panelsReady = false
    private var drainStarted = false
    private var initialDrainFinished = false
    private struct RuntimeConnection {
        let owner: JournalOwner
        let identity: JournalRuntimeIdentity
        let subscriptionID: UUID
    }
    private var runtimeConnections: [UUID: RuntimeConnection] = [:]
    private var sink: (@Sendable (UUID, JournalSnapshot?, JournalMailboxBoundary?, UUID?) -> Void)?

    init(store: JournalStore? = nil) {
        self.store = store
    }

    #if DEBUG
    /// Drain a fixture's startup batch and the refresh it enqueues. No sleeps
    /// or wall-clock assumptions in negative continuity/replacement tests.
    func synchronizeRuntimeForTesting() {
        startupQueue.sync {}
        startupQueue.sync {}
    }

    /// Replaces the backing store for a test that exercises the socket append
    /// route. Return the previous store so the caller can restore it afterward.
    @discardableResult
    func replaceStoreForTesting(_ store: JournalStore?) -> JournalStore? {
        openLock.lock()
        defer { openLock.unlock() }
        lock.lock()
        defer { lock.unlock() }
        let previous = self.store
        self.store = store
        storageError = nil
        return previous
    }
    #endif

    func register(panelID: UUID, workspaceID: UUID) {
        lock.lock(); let changed = targets[panelID] != workspaceID; targets[panelID] = workspaceID; lock.unlock()
        if changed { refreshOwners([panelID]) }
    }
    func remove(panelID: UUID) {
        SupervisorMonitor.shared.remove(panel: panelID)
        lock.lock()
        targets.removeValue(forKey: panelID)
        runtimeConnections.removeValue(forKey: panelID)
        hcStatusOwners.removeValue(forKey: panelID)
        let hadProjection = snapshots.removeValue(forKey: panelID) != nil
        turnStartedMs.removeValue(forKey: panelID)
        lastTurnEnds.removeValue(forKey: panelID)
        openAsks.removeValue(forKey: panelID)
        ownerRecoveryRefusals.removeValue(forKey: panelID)
        responseGate.clear(panel: panelID)
        let callback = sink
        lock.unlock()
        // A removed tab is a real close. The sink queues its own work and does not wait on UI.
        if hadProjection { callback?(panelID, nil, nil, nil) }
    }
    /// Called synchronously by the existing conversation actor after a real identity change.
    /// Snapshot readers never wait on that actor, including the typing/notification paths.
    func setOwner(panelID: UUID, owner: JournalOwner?) {
        lock.lock()
        guard owners[panelID] != owner else { lock.unlock(); return }
        let previous = owners[panelID] ?? hcStatusOwners[panelID]
        owners[panelID] = owner
        if runtimeConnections[panelID]?.owner != owner { runtimeConnections.removeValue(forKey: panelID) }
        guard previous != (owner ?? hcStatusOwners[panelID]) else { lock.unlock(); return }
        SupervisorMonitor.shared.remove(panel: panelID, reason: "owner_changed")
        let hadProjection = snapshots.removeValue(forKey: panelID) != nil
        turnStartedMs.removeValue(forKey: panelID)
        lastTurnEnds.removeValue(forKey: panelID)
        openAsks.removeValue(forKey: panelID)
        responseGate.clear(panel: panelID)
        let callback = sink
        lock.unlock()
        if hadProjection { callback?(panelID, nil, nil, nil) }
        if let owner, owner.agentKind == "codex" {
            registerCodexHookGap(owner)
        }
        refreshOwners([panelID])
    }

    func setHCStatusOwner(panelID: UUID, owner: JournalOwner?) {
        lock.lock()
        guard targets[panelID] != nil else { lock.unlock(); return }
        let previous = owners[panelID] ?? hcStatusOwners[panelID]
        hcStatusOwners[panelID] = owner
        let current = owners[panelID] ?? owner
        guard previous != current else { lock.unlock(); return }
        SupervisorMonitor.shared.remove(panel: panelID, reason: "owner_changed")
        let hadProjection = snapshots.removeValue(forKey: panelID) != nil
        turnStartedMs.removeValue(forKey: panelID)
        lastTurnEnds.removeValue(forKey: panelID)
        openAsks.removeValue(forKey: panelID)
        responseGate.clear(panel: panelID)
        let callback = sink
        lock.unlock()
        if hadProjection { callback?(panelID, nil, nil, nil) }
        refreshOwners([panelID])
    }

    /// Codex currently has only the root `notify` completion rail. Record that
    /// bounded provider gap only after ConversationStore has established an
    /// exact causal owner; a wrapper claim or a sessionless observer must not
    /// create a live projection. The control event changes health only and is
    /// intentionally kept off the actor, socket and typing paths.
    private func registerCodexHookGap(_ owner: JournalOwner) {
        startupQueue.async { [self] in
            guard isEligible(owner), let workspaceID = target(panelID: owner.panelID) else { return }
            var draft = JournalDraft(
                kind: .stateChanged,
                emittedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                panelID: owner.panelID,
                workspaceID: workspaceID,
                sessionID: owner.sessionID,
                agentKind: owner.agentKind,
                source: .c11,
                adapter: .c11,
                nativeEvent: "adapter_gap"
            )
            draft.signal = .adapterGap
            _ = try? append(draft)
        }
    }
    func refreshOwners(_ panelIDs: [UUID]? = nil) {
        lock.lock(); let ids = panelIDs ?? Array(targets.keys); let ready = started; lock.unlock()
        guard ready, !ids.isEmpty else { return }
        startupQueue.async { [self] in
            guard let store = try? storage() else { return }
            for id in ids {
                guard let owner = exactOwner(panelID: id), let baseline = try? store.current(owner: owner) else { continue }
                let attached = baseline.appInstanceID == store.instanceID ? baseline : JournalReplayPolicy.restored(baseline)
                publish(attached)
                try? hydrateCaches(store: store, snapshot: attached)
            }
        }
    }
    /// A session a real ref refused stays refused for the panel's life, so its
    /// later hooks skip the actor hop. A stale or dead-process rejection is
    /// not recorded: the panel's current session must stay free to recover.
    static let ownerRecoveryRefusalLimit = 16

    func ownerRecoveryRefused(_ owner: JournalOwner) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return ownerRecoveryRefusals[owner.panelID]?.contains(owner.sessionID) == true
    }

    func noteOwnerRecoveryRefused(_ owner: JournalOwner) {
        lock.lock(); defer { lock.unlock() }
        var refused = ownerRecoveryRefusals[owner.panelID] ?? []
        guard refused.count < Self.ownerRecoveryRefusalLimit else { return }
        refused.insert(owner.sessionID)
        ownerRecoveryRefusals[owner.panelID] = refused
    }

    func snapshot(panelID: UUID) -> JournalSnapshot? {
        lock.lock(); defer { lock.unlock() }; return snapshots[panelID]
    }

    /// A native bridge proves that the exact process behind an earlier hook
    /// still exists. It proves no new turn: only the stored phase is projected,
    /// after the existing offline drain has had its chance to record Stop.
    func runtimeConnected(owner: JournalOwner, identity: JournalRuntimeIdentity, subscriptionID: UUID,
                          isCurrent: () -> Bool = { true }) {
        lock.lock()
        guard isCurrent() else { lock.unlock(); return }
        runtimeConnections[owner.panelID] = RuntimeConnection(owner: owner, identity: identity, subscriptionID: subscriptionID)
        lock.unlock()
        refreshOwners([owner.panelID])
    }

    func runtimeDisconnected(panelID: UUID, subscriptionID: UUID) {
        lock.lock()
        guard runtimeConnections[panelID]?.subscriptionID == subscriptionID else { lock.unlock(); return }
        runtimeConnections.removeValue(forKey: panelID)
        lock.unlock()
        refreshOwners([panelID])
    }

    /// Called under the coordinator lock. No disk, process probing or new
    /// journal watermark: offline events must remain eligible after reconnect.
    private func projectRuntimeContinuity(_ snapshot: JournalSnapshot) -> JournalSnapshot {
        guard initialDrainFinished,
              let connection = runtimeConnections[snapshot.owner.panelID],
              connection.owner == snapshot.owner,
              snapshot.owner.agentKind == "claude-code",
              snapshot.runtimeIdentity == connection.identity,
              snapshot.phase != .unknown else { return snapshot }
        var copy = snapshot
        copy.connection = .live
        copy.confirmation = .confirmed
        return copy
    }
    func target(panelID: UUID) -> UUID? {
        lock.lock(); defer { lock.unlock() }; return targets[panelID]
    }
    func health() -> JournalError? {
        lock.lock(); defer { lock.unlock() }; return storageError
    }

    func runtimeStatus() throws -> [String: Any] {
        let store = try storage()
        let coverage = try store.coverage()
        return ["writer_instance_id": store.instanceID.uuidString,
                "first_available_sequence": coverage.first,
                "high_water_sequence": coverage.highWater,
                "last_observation_ms": coverage.lastObservation,
                "health": health()?.rawValue ?? "ok"]
    }

    func clear() throws {
        try startupQueue.sync {
            try storage().clear()
        }
        lock.lock()
        let panelIDs = Array(snapshots.keys)
        snapshots.removeAll()
        runtimeConnections.removeAll()
        lastTurnEnds.removeAll()
        storageError = nil
        let callback = sink
        lock.unlock()
        for panelID in panelIDs {
            SupervisorMonitor.shared.remove(panel: panelID, reason: "journal_cleared")
            callback?(panelID, nil, nil, nil)
        }
    }

    /// Existing metadata readback can expose this value without consulting SQLite.
    func readback(panelID: UUID, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) -> [String: Any] {
        lock.lock(); let state = snapshots[panelID]; let error = storageError; lock.unlock()
        guard let state else {
            return ["phase": "unknown", "health": error == nil ? "ok" : "degraded",
                    "connection": "unknown", "confirmation": "unconfirmed", "coverage": "unavailable",
                    "error_code": error?.rawValue as Any? ?? NSNull()]
        }
        return [
            "phase": state.phase.rawValue, "reason": state.reason?.rawValue as Any? ?? NSNull(),
            "turn_outcome": state.turnOutcome as Any? ?? NSNull(),
            "usage_limit": state.usageLimit?.kind.rawValue as Any? ?? NSNull(),
            "source": state.source.rawValue, "confidence_rank": state.rank,
            "since_ms": state.sinceMs, "observed_at_ms": state.observedAtMs, "sequence": state.lastSequence,
            "confirmation": state.confirmation.rawValue, "connection": state.connection.rawValue,
            "health": error == nil ? state.health.rawValue : "degraded",
            "freshness": state.isFresh(at: now) ? "fresh" : "stale",
            "coverage": state.isHistorical ? "historical" : (state.timingUncertain ? "timing_uncertain" : "observed"),
            "error_code": error?.rawValue as Any? ?? NSNull()
        ]
    }
    func start(onProjection: @escaping @Sendable (UUID, JournalSnapshot?, JournalMailboxBoundary?, UUID?) -> Void) {
        lock.lock()
        sink = onProjection
        guard !started else { lock.unlock(); return }
        started = true
        lock.unlock()
        startupQueue.async { [self] in
            do {
                let store = try storage()
                for baseline in try store.baselines() {
                    if isEligible(baseline.owner) {
                        publish(baseline.appInstanceID == store.instanceID ? baseline : JournalReplayPolicy.restored(baseline))
                    }
                }
                try cacheClocks(store)
                beginDrainIfReady()
            } catch { setError(error) }
        }
    }

    func startupSeedReady() { lock.lock(); seedReady = true; lock.unlock(); beginDrainIfReady() }
    func startupPanelsReady() { lock.lock(); panelsReady = true; lock.unlock(); beginDrainIfReady() }
    private func beginDrainIfReady() {
        lock.lock()
        guard started, seedReady, panelsReady, !drainStarted else { lock.unlock(); return }
        drainStarted = true
        lock.unlock()
        startupQueue.async { [self] in
            do { drain(store: try storage(), first: true) } catch { setError(error) }
        }
    }

    // A single lock protects lazy initialization; no UI code takes this path.
    private let openLock = NSLock()
    private func storage() throws -> JournalStore {
        openLock.lock(); defer { openLock.unlock() }
        lock.lock(); let existing = store; lock.unlock()
        if let existing { return existing }
        let layout = try JournalStorageLayout.resolve(bundleID: Bundle.main.bundleIdentifier)
        let created = try JournalStore(layout: layout)
        lock.lock(); store = created; storageError = nil; lock.unlock()
        return created
    }

    func isEligible(_ owner: JournalOwner) -> Bool { exactOwner(panelID: owner.panelID) == owner }
    func exactOwner(panelID: UUID) -> JournalOwner? {
        lock.lock(); defer { lock.unlock() }
        return targets[panelID] == nil ? nil : (owners[panelID] ?? hcStatusOwners[panelID])
    }

    func append(_ draft: JournalDraft, historical: Bool = false, interactivePID: Int32? = nil,
                verifiedRuntimeIdentity: JournalRuntimeIdentity? = nil,
                sessionEndRootExit: JournalRootExitWitness? = nil) throws -> JournalAppendResult {
        try append(draft, historical: historical, interactivePID: interactivePID, transcriptClockEvidence: false,
                   verifiedRuntimeIdentity: verifiedRuntimeIdentity, sessionEndRootExit: sessionEndRootExit)
    }

    /// Transcript observations arrive only from the bounded in-process reader,
    /// which assigns the registered adapter version after parsing native time.
    func appendTranscript(_ draft: JournalDraft) throws -> JournalAppendResult {
        try append(draft, historical: false, interactivePID: nil, transcriptClockEvidence: true, verifiedRuntimeIdentity: nil)
    }

    /// Called by the verified inventory consumer, never by socket/spool input.
    func appendHCStatus(_ draft: JournalDraft) throws -> JournalAppendResult {
        try append(draft, historical: false, interactivePID: nil,
                   transcriptClockEvidence: false, hcStatusEvidence: true)
    }

    private func append(
        _ draft: JournalDraft,
        historical: Bool,
        interactivePID: Int32?,
        transcriptClockEvidence: Bool,
        verifiedRuntimeIdentity: JournalRuntimeIdentity? = nil,
        hcStatusEvidence: Bool = false,
        sessionEndRootExit: JournalRootExitWitness? = nil
    ) throws -> JournalAppendResult {
        var draft = draft
        // C11-499: the panel is the identity. A hook from a panel that moved
        // after its shell started names the workspace it started in; record
        // the workspace the panel is registered in now. A spooled (historical)
        // draft keeps its own: it may already be stored under it.
        if !historical, let panelID = draft.panelID, draft.workspaceID != nil,
           let live = target(panelID: panelID), live != draft.workspaceID {
            draft.workspaceID = live
        }
        do {
            let eligible = draft.owner.map { isEligible($0) && target(panelID: $0.panelID) == draft.workspaceID } ?? false
            let model = draft.panelID.flatMap { panelID in target(panelID: panelID).flatMap { workspaceID in
                PanelMetadataStore.shared.metadataValue(workspaceId: workspaceID, surfaceId: panelID, key: MetadataKey.model) as? String
            } }.flatMap { value in
                !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy {
                    (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 58, 95].contains($0)
                } ? value : nil
            }
            var context = transcriptClockEvidence
                ? JournalContext.forTranscriptAppend(draft: draft, eligible: eligible,
                                                     historical: historical, modelID: model)
                : JournalContext.forAppend(draft: draft, eligible: eligible,
                                           historical: historical, modelID: model)
            if !historical { context.verifiedRuntimeIdentity = verifiedRuntimeIdentity }
            if !historical { context.sessionEndRootExit = sessionEndRootExit }
            context.hcStatusEvidence = hcStatusEvidence && draft.adapter == .hcStatus
            // C11-796: the panel is open here and the event is its own, but another session is its current one.
            context.displaced = !eligible && !historical && (draft.source == .hook || draft.source == .plugin)
                && draft.panelID.flatMap(target(panelID:)) == draft.workspaceID && draft.workspaceID != nil
            let result = try storage().append(
                draft: draft,
                context: context
            )
            rememberApplied(draft: draft, result: result)
            if let changed = result.changedSnapshot {
                let boundary = JournalMailboxBoundary.make(draft: draft, result: result, historical: historical,
                                                           pid: interactivePID,
                                                           verifiedNativeClock: context.verifiedNativeClock)
                let opensAsk = [JournalKind.questionRequested, .planReviewRequested, .approvalRequested].contains(draft.kind)
                let eventID = opensAsk && !historical && !result.receipt.replayed && result.receipt.projectionEffect == .applied
                    ? result.receipt.eventID : nil
                // Publish before the receipt returns. The display note follows this receipt on the
                // same caller, and a queued publish drops that note. The sink only enqueues its own
                // work; this does not wait on the UI.
                publish(changed, boundary: boundary, eventID: eventID)
            }
            if !historical, !result.receipt.replayed {
                emitLifecycle(draft: draft, result: result)
                SupervisorMonitor.shared.applied(draft, result: result)
            }
            lock.lock(); storageError = nil; lock.unlock()
            return result
        } catch { setError(error); throw error }
    }

    private func publish(_ value: JournalSnapshot, boundary: JournalMailboxBoundary? = nil, eventID: UUID? = nil) {
        lock.lock()
        guard targets[value.owner.panelID] != nil,
              (owners[value.owner.panelID] ?? hcStatusOwners[value.owner.panelID]) == value.owner else { lock.unlock(); return }
        let value = projectRuntimeContinuity(value)
        let old = snapshots[value.owner.panelID]
        guard old?.owner != value.owner || (old?.lastSequence ?? -1) <= value.lastSequence else { lock.unlock(); return }
        snapshots[value.owner.panelID] = value
        let callback = sink
        lock.unlock()
        SupervisorMonitor.shared.observe(value)
        callback?(value.owner.panelID, value, boundary, eventID)
    }

    private func drain(store: JournalStore, first: Bool) {
        let counts = autoreleasepool {
            JournalSpool(layout: store.layout).drain(limit: first ? 1000 : 100, durationMs: first ? 2000 : 200,
                now: Int64(Date().timeIntervalSince1970 * 1000)) { [self] draft in
                    _ = try append(draft, historical: true)
                }
        }
        if counts.remaining {
            startupQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [self] in drain(store: store, first: false) }
        } else {
            lock.lock()
            initialDrainFinished = true
            let ids = Array(runtimeConnections.keys)
            lock.unlock()
            refreshOwners(ids)
        }
    }
    func cachedTurnStartedMs(panelID: UUID) -> Int64? {
        lock.lock(); defer { lock.unlock() }
        return turnStartedMs[panelID]
    }

    func cachedLastTurnEndedMs(panelID: UUID) -> Int64? {
        lock.lock(); defer { lock.unlock() }
        return lastTurnEnds[panelID]?.ms
    }

    func registeredTargets() -> [UUID: UUID] {
        lock.lock(); defer { lock.unlock() }
        return targets
    }

    /// One lock lookup. Draft building happens on the startup queue, never here.
    func noteOperatorSubmit(panelID: UUID, keyCode: UInt16, modifierRaw: UInt, isRepeat: Bool, synthesizing: Bool, hasMarkedText: Bool) {
        lock.lock()
        guard let ask = openAsks[panelID] else { lock.unlock(); return }
        let accepted = AgentRoster.isOperatorSubmit(
            keyCode: keyCode, modifierRaw: modifierRaw, isRepeat: isRepeat,
            synthesizing: synthesizing, hasMarkedText: hasMarkedText,
            requiresPickerCommit: ask.requiresPickerCommit,
            pickerKeyCode: ask.pickerKeyCode, pickerModifierRaw: ask.pickerModifierRaw)
        guard accepted, responseGate.begin(panel: panelID, ask: ask.eventID) else { lock.unlock(); return }
        let captured = ask
        lock.unlock()
        startupQueue.async { [self] in enqueueResponse(panelID: panelID, ask: captured) }
    }

    func noteTextBoxSubmit(panelID: UUID) {
        lock.lock()
        guard let ask = openAsks[panelID], responseGate.begin(panel: panelID, ask: ask.eventID) else { lock.unlock(); return }
        let captured = ask
        lock.unlock()
        startupQueue.async { [self] in enqueueResponse(panelID: panelID, ask: captured) }
    }

    func rosterDocument(live: [AgentRoster.LivePanel], now: Int64) -> [String: Any] {
        do {
            let store = try storage()
            let currents = try store.listCurrent().map { row in
                let attached = row.appInstanceID == store.instanceID ? row : JournalReplayPolicy.restored(row)
                lock.lock(); defer { lock.unlock() }
                return projectRuntimeContinuity(attached)
            }
            let unattributed = try store.unattributedCount()
            let coverage = try store.coverage()
            var events: [String: [AgentRoster.RetainedEvent]] = [:]
            var truncated: Set<String> = []
            for row in currents where row.isHistorical {
                let page = try store.retainedOwnerEvents(
                    owner: row.owner, throughSequence: row.lastSequence, limit: AgentRoster.restoreLimit)
                events[row.owner.key] = page.events
                if page.truncated { truncated.insert(row.owner.key) }
            }
            return AgentRoster.document(
                live: live, currents: currents, eventsByOwner: events, truncatedOwners: truncated,
                unattributed: unattributed, storePruned: coverage.first > 1, storageAvailable: true,
                healthDegraded: health() != nil, now: now, liveIdentity: "available")
        } catch {
            return AgentRoster.document(
                live: live, currents: [], eventsByOwner: [:], truncatedOwners: [],
                unattributed: 0, storePruned: false, storageAvailable: false,
                healthDegraded: true, now: now, liveIdentity: "available")
        }
    }

    private func enqueueResponse(panelID: UUID, ask: JournalOpenAsk) {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let draft = JournalDraft(
            kind: .stateChanged, emittedAtMs: now, panelID: ask.owner.panelID, workspaceID: ask.workspaceID,
            sessionID: ask.owner.sessionID, agentKind: ask.owner.agentKind, source: .c11, adapter: .c11,
            nativeEvent: "operator_response", requestID: ask.requestID ?? ask.eventID.uuidString, signal: .operatorResponse)
        do {
            _ = try append(draft)
            lock.lock(); responseGate.succeed(panel: panelID, ask: ask.eventID); lock.unlock()
        } catch {
            lock.lock(); responseGate.fail(panel: panelID, ask: ask.eventID); lock.unlock()
        }
    }

    private func emitLifecycle(draft: JournalDraft, result: JournalAppendResult) {
        guard let panel = draft.panelID, let workspace = draft.workspaceID,
              let payload = AgentRoster.lifecyclePayload(
                effect: result.receipt.projectionEffect, from: result.fromPhase, to: result.toPhase,
                panel: panel, agent: draft.agentKind, reason: result.changedSnapshot?.reason) else { return }
        EventEmitter.shared.emitLifecycleChanged(workspace: workspace, panel: panel, payload: payload)
    }

    private func rememberApplied(draft: JournalDraft, result: JournalAppendResult) {
        guard result.receipt.projectionEffect == .applied, let panel = draft.panelID, let snap = result.changedSnapshot else { return }
        lock.lock()
        defer { lock.unlock() }
        // Fleet's clock eligibility must not suppress the existing turn/ask
        // caches when a panel moves during the journal write.
        if owners[panel] == snap.owner, targets[panel] == snap.workspaceID,
           [.turnCompleted, .turnInterrupted].contains(draft.kind), result.toPhase == .idle,
           result.receipt.sequence > (lastTurnEnds[panel]?.sequence ?? -1) {
            let ms = draft.timeQuality == .nativeLocal
                ? (draft.occurredAtMs ?? result.receipt.committedAtMs) : result.receipt.committedAtMs
            lastTurnEnds[panel] = (result.receipt.sequence, ms)
        }
        if draft.kind == .turnStarted, snap.turnID == nil || snap.turnID == draft.turnID {
            let ms = draft.timeQuality == .nativeLocal ? (draft.occurredAtMs ?? result.receipt.committedAtMs) : result.receipt.committedAtMs
            turnStartedMs[panel] = ms
        }
        if snap.phase == .blocked, AgentRoster.isAsk(draft.kind), let ask = JournalOpenAsk.make(draft: draft, snapshot: snap, committedAtMs: result.receipt.committedAtMs) {
            responseGate.clear(panel: panel)
            openAsks[panel] = ask
        } else if snap.phase != .blocked {
            openAsks.removeValue(forKey: panel)
            responseGate.clear(panel: panel)
        } else if let current = openAsks[panel], snap.requestID != nil, current.requestID != snap.requestID {
            openAsks.removeValue(forKey: panel)
        }
    }

    private func cacheClocks(_ store: JournalStore) throws {
        lock.lock()
        let rows = snapshots
        lock.unlock()
        for (panel, snap) in rows {
            guard panel == snap.owner.panelID else { continue }
            try hydrateCaches(store: store, snapshot: snap)
        }
    }

    private func hydrateCaches(store: JournalStore, snapshot snap: JournalSnapshot) throws {
        guard isEligible(snap.owner), target(panelID: snap.owner.panelID) == snap.workspaceID else { return }
        let panel = snap.owner.panelID
        let page = try store.retainedOwnerEvents(
            owner: snap.owner, throughSequence: snap.lastSequence, limit: AgentRoster.restoreLimit)
        let turn = AgentRoster.turnStartMs(turnID: snap.turnID, throughSequence: snap.lastSequence, eventsNewestFirst: page.events)
        let ended = AgentRoster.lastTurnEndMs(throughSequence: snap.lastSequence, eventsNewestFirst: page.events)
        let restored = AgentRoster.restoredAsk(snapshot: snap, eventsNewestFirst: page.events)
        lock.lock()
        defer { lock.unlock() }
        guard (owners[panel] ?? hcStatusOwners[panel]) == snap.owner, targets[panel] == snap.workspaceID,
              snapshots[panel]?.owner == snap.owner,
              (snapshots[panel]?.lastSequence ?? Int64.max) <= snap.lastSequence else { return }
        if turnStartedMs[panel] == nil, let turn { turnStartedMs[panel] = turn }
        if lastTurnEnds[panel] == nil, let ended { lastTurnEnds[panel] = (snap.lastSequence, ended) }
        if openAsks[panel] == nil, let restored, let workspace = snap.workspaceID {
            openAsks[panel] = JournalOpenAsk(
                owner: snap.owner, workspaceID: workspace, requestID: restored.requestID,
                eventID: restored.eventID, openedAtMs: restored.openedAtMs,
                requiresPickerCommit: JournalOpenAsk.requiresPickerCommit(draft: restored.draft),
                pickerKeyCode: JournalOpenAsk.pickerKeyCode(draft: restored.draft),
                pickerModifierRaw: 0)
        }
    }

    private func setError(_ error: Error) {
        let code = (error as? JournalError) ?? .unavailable
        guard [.busy, .full, .unavailable, .unsupportedVersion].contains(code) else { return }
        lock.lock()
        storageError = code
        let degraded = snapshots.values.map { value -> JournalSnapshot in
            var copy = value; copy.health = .degraded; return copy
        }
        for value in degraded { snapshots[value.owner.panelID] = value }
        let callback = sink
        lock.unlock()
        for value in degraded { callback?(value.owner.panelID, value, nil, nil) }
    }
}

struct JournalOpenAsk: Sendable {
    let owner: JournalOwner
    let workspaceID: UUID
    let requestID: String?
    let eventID: UUID
    let openedAtMs: Int64
    /// Exact provider pickers require their own committed key; unknown keys stay unavailable.
    let requiresPickerCommit: Bool
    let pickerKeyCode: UInt16?
    let pickerModifierRaw: UInt

    static func make(draft: JournalDraft, snapshot: JournalSnapshot, committedAtMs: Int64) -> JournalOpenAsk? {
        guard let owner = draft.owner, let workspace = draft.workspaceID ?? snapshot.workspaceID else { return nil }
        let opened = draft.timeQuality == .nativeLocal ? (draft.occurredAtMs ?? committedAtMs) : committedAtMs
        return JournalOpenAsk(owner: owner, workspaceID: workspace, requestID: draft.requestID, eventID: draft.eventID,
                              openedAtMs: opened, requiresPickerCommit: requiresPickerCommit(draft: draft),
                              pickerKeyCode: pickerKeyCode(draft: draft), pickerModifierRaw: 0)
    }

    static func requiresPickerCommit(draft: JournalDraft?) -> Bool {
        guard let draft,
              draft.kind == .questionRequested,
              draft.nativeEvent == "PreToolUse",
              draft.toolClass == .askUserQuestion,
              draft.source == .hook,
              draft.adapter == .claudeHook,
              draft.agentKind == "claude-code" else { return false }
        return true
    }

    static func pickerKeyCode(draft: JournalDraft?) -> UInt16? {
        guard requiresPickerCommit(draft: draft) else { return nil }
        return AgentRoster.pickerCommitKeyCode
    }
}

/// A live turn edge the mailbox stdin gate acts on. Hook and plugin turn edges
/// count at commit time. A transcript turn end counts too, stamped with the
/// agent's own clock: the 10 s transcript poll can fold a Codex turn end before
/// its notify hook lands (the hook then folds as duplicate evidence), and a
/// transcript is Grok's only journal turn source (C11-365). The gate ignores a
/// turn end older than the newest Return typed into the panel, so a late poll
/// cannot reopen it over a newer turn. A transcript turn start is not a
/// boundary: the Return that started the turn already closed the gate.
///
/// A live session start (a fresh launch, or a resumed session re-attaching) is
/// an `attached` edge: it names the interactive process, and the gate rings
/// it only through the screen read (C11-398), whether the start left the
/// session `unknown` or, from a verified interactive Claude, `idle` (C11H-322).
/// Whether a hook may recover its panel's lost owner (C11-580). A positive
/// interactive PID is not provenance: a hook request can be processed after
/// its Claude exited and the next one started in the same panel.
enum JournalOwnerRecovery {
    /// The hook's interactive process is alive, owns its terminal's
    /// foreground, and started no later than the event: a dead, suspended,
    /// backgrounded or PID-reusing process fails. The same kernel facts the
    /// doorbell's terminal-ownership check reads.
    static func isLiveSource(_ info: MailboxAgentForeground.ProcessTerminalInfo?, emittedAtMs: Int64) -> Bool {
        guard let info, !info.isZombie,
              info.terminalDevice != -1,  // NODEV: no controlling terminal
              info.processGroup == info.terminalForegroundGroup,
              info.startTime > 0 else { return false }
        return Int64(info.startTime / 1_000) <= emittedAtMs
    }

    private static let probeLock = NSLock()
    nonisolated(unsafe) private static var probe: (pid_t) -> MailboxAgentForeground.ProcessTerminalInfo? =
        MailboxAgentForeground.processTerminalInfo(pid:)

    static func processInfo(pid: pid_t) -> MailboxAgentForeground.ProcessTerminalInfo? {
        probeLock.lock(); let current = probe; probeLock.unlock()
        return current(pid)
    }

    #if DEBUG
    /// Tests stand in for the kernel; returns the previous probe.
    @discardableResult
    static func replaceProcessProbeForTesting(
        _ replacement: @escaping (pid_t) -> MailboxAgentForeground.ProcessTerminalInfo?
    ) -> (pid_t) -> MailboxAgentForeground.ProcessTerminalInfo? {
        probeLock.lock(); defer { probeLock.unlock() }
        let previous = probe
        probe = replacement
        return previous
    }
    #endif
}

struct JournalMailboxBoundary: Sendable {
    let working: Bool
    let pid: Int32?
    let at: Date
    /// A hook or plugin edge without an interactive PID came from a headless
    /// run nested in the panel. A transcript edge follows the panel's exact
    /// owner and never carries a PID.
    let headless: Bool
    var attached = false
    /// C11-751: this turn end closes a turn that had a prompt queued in it, at this time
    /// (`ClaudeQueuedPrompt`). Claude may already be in that prompt's own turn.
    var queuedPromptAt: Date? = nil
    /// `verifiedNativeClock` is the append route's own evidence (only the
    /// in-process transcript reader sets it); a draft's fields alone never
    /// qualify a transcript turn end.
    static func make(draft: JournalDraft, result: JournalAppendResult, historical: Bool, pid: Int32?,
                     verifiedNativeClock: Bool = false) -> Self? {
        guard !historical, !result.receipt.replayed, result.receipt.projectionEffect == .applied,
              !draft.isChild, let state = result.changedSnapshot, state.confirmation == .confirmed else { return nil }
        let committedAtMs = result.receipt.committedAtMs
        switch draft.source {
        case .hook, .plugin:
            // C11H-322: a verified start lands at the prompt (idle), still an
            // attach: the gate rings it through the screen read, as C11-398.
            if draft.kind == .sessionStarted, [.unknown, .idle].contains(state.phase) {
                return Self(working: false, pid: pid,
                            at: Date(timeIntervalSince1970: Double(committedAtMs) / 1000),
                            headless: pid == nil, attached: true)
            }
            // C11H-237: a turn that ended in an error (Claude's StopFailure)
            // is over too: the agent is back at its prompt.
            guard (draft.kind == .turnStarted && state.phase == .working)
                    || (draft.kind == .turnCompleted && state.phase == .idle)
                    || (draft.kind == .errorReported && state.phase == .error) else { return nil }
            // The error edge carries the hook's own time (never later than the
            // commit), so a StopFailure emitted before a newer submit is stale
            // at the gate and cannot reopen the prompt into the next turn.
            let atMs = draft.kind == .errorReported ? min(draft.emittedAtMs, committedAtMs) : committedAtMs
            return Self(working: state.phase == .working, pid: pid,
                        at: Date(timeIntervalSince1970: Double(atMs) / 1000),
                        headless: pid == nil,
                        queuedPromptAt: draft.kind == .turnStarted ? nil : ClaudeQueuedPrompt.queuedAt(state))
        case .keypress:
            // C11H-123: the composer showed that the Return which started a
            // remote Codex's turn submitted nothing. The reducer applies that
            // only to a turn a Return alone started (`return_started_nothing`),
            // so the agent is back at its prompt and the mailbox opens.
            guard draft.kind == .idleObserved, state.phase == .idle else { return nil }
            return Self(working: false, pid: nil,
                        at: Date(timeIntervalSince1970: Double(committedAtMs) / 1000),
                        headless: false)
        case .transcript:
            // An interrupted turn is over too (Codex `turn_aborted`, Claude's
            // Esc marker): the agent is back at its prompt.
            guard [.turnCompleted, .turnInterrupted].contains(draft.kind), state.phase == .idle, verifiedNativeClock,
                  let endedAtMs = draft.occurredAtMs else { return nil }
            // Never later than c11 recorded it: a skewed agent clock must not
            // stamp the gate in the future.
            return Self(working: false, pid: nil,
                        at: Date(timeIntervalSince1970: Double(min(endedAtMs, committedAtMs)) / 1000),
                        headless: false, queuedPromptAt: ClaudeQueuedPrompt.queuedAt(state))
        default:
            return nil
        }
    }

    /// Whether this boundary still describes the panel after a newer snapshot
    /// replaced its own: same owner, and the current phase agrees with the
    /// edge. Appends for one panel finish on several threads, so an older edge
    /// can arrive after a newer state; one that disagrees is dropped. An
    /// attach also holds over a later turn end's `idle` (C11H-322): harmless,
    /// because the gate drops an attach older than the turns it already knows
    /// (`MailboxStdinBuffer.noteAgentAttached`).
    func stillHolds(projected: JournalSnapshot?, current: JournalSnapshot?) -> Bool {
        guard let projected, let current, current.owner == projected.owner else { return false }
        if attached { return [.unknown, .idle].contains(current.phase) }
        return working ? [.working, .blocked].contains(current.phase) : [.idle, .error].contains(current.phase)
    }
}
