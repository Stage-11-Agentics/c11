import AppKit
import Carbon.HIToolbox
import CryptoKit
import Foundation
import OSLog
import Bonsplit
import WebKit

// C11-295 / C11-282 shared caller policy. Each main hop owns a one-shot
// completion with the same monotonic deadline. Late producers retain their own
// payload until cleanup; they never write into a returned stack variable.
final class TerminalReadCompletion<Value>: @unchecked Sendable {
    let deadline: DispatchTime
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var value: Value?
    private var finished = false
    private var abandoned = false

    init(deadline: DispatchTime) { self.deadline = deadline }

    var isAbandoned: Bool {
        lock.lock()
        defer { lock.unlock() }
        return abandoned || DispatchTime.now() >= deadline
    }

    @discardableResult
    func complete(_ value: Value) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished, !abandoned, DispatchTime.now() < deadline else { return false }
        self.value = value
        finished = true
        semaphore.signal()
        return true
    }

    func wait() -> Value? {
        _ = semaphore.wait(timeout: deadline)
        lock.lock()
        defer { lock.unlock() }
        guard finished, DispatchTime.now() < deadline else {
            abandoned = true
            value = nil
            return nil
        }
        return value
    }
}

/// Independently owned region bytes, never a borrowed Ghostty allocation.
struct TerminalReadBytes {
    var viewport: Data?
    var screen: Data?
    var history: Data?
    var active: Data?

    func formatted(includeScrollback: Bool, lineLimit: Int?) -> String? {
        func decode(_ data: Data?) -> String? { data.map { String(decoding: $0, as: UTF8.self) } }
        var output: String
        if includeScrollback {
            var candidates: [String] = []
            if let screen = decode(screen) { candidates.append(screen) }
            if history != nil || active != nil {
                var merged = decode(history) ?? ""
                if let active = decode(active) {
                    if !merged.isEmpty, !merged.hasSuffix("\n"), !active.isEmpty { merged.append("\n") }
                    merged.append(active)
                }
                candidates.append(merged)
            }
            func score(_ text: String) -> (Int, Int) {
                (text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count, text.utf8.count)
            }
            guard let best = candidates.max(by: { score($0) < score($1) }) else { return nil }
            output = best
        } else {
            guard let viewport = decode(viewport) else { return nil }
            output = viewport
        }
        if let lineLimit {
            guard lineLimit > 0 else { return "" }
            let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count > lineLimit { output = lines.suffix(lineLimit).joined(separator: "\n") }
        }
        return output
    }
}

/// Copies a native prompt-region read into Swift values. Every cell field is
/// carried: faint, italic, and explicit truecolor (nil when unset). A count
/// past the buffers, or a row past the cells, drops the read.
enum PromptRegionNativeImport {
    static func snapshot(
        native: ghostty_prompt_region_s,
        rows nativeRows: [ghostty_prompt_region_row_s],
        cells nativeCells: [ghostty_prompt_region_cell_s],
        text nativeText: [CChar]
    ) -> PromptRegionSnapshot? {
        let rowCount = Int(native.row_count)
        let cellCount = Int(native.cell_count)
        let textCount = Int(native.text_len)
        guard rowCount <= nativeRows.count,
              cellCount <= nativeCells.count,
              textCount <= nativeText.count else { return nil }

        var rows: [PromptRegionRow] = []
        rows.reserveCapacity(rowCount)
        for row in nativeRows.prefix(rowCount) {
            let cellStart = Int(row.cell_start)
            let rowCellCount = Int(row.cell_count)
            guard cellStart <= cellCount, rowCellCount <= cellCount - cellStart else { return nil }
            rows.append(PromptRegionRow(
                screenY: Int(row.screen_y),
                cellRange: cellStart..<(cellStart + rowCellCount),
                softWrap: row.soft_wrap,
                wrapContinuation: row.wrap_continuation
            ))
        }

        var cells: [PromptRegionCell] = []
        cells.reserveCapacity(cellCount)
        for cell in nativeCells.prefix(cellCount) {
            cells.append(PromptRegionCell(
                textOffset: Int(cell.text_offset),
                textLength: Int(cell.text_len),
                faint: cell.faint,
                italic: cell.italic,
                fg: cell.fg_rgb_set ? cell.fg_rgb : nil,
                bg: cell.bg_rgb_set ? cell.bg_rgb : nil
            ))
        }
        let text = nativeText.withUnsafeBufferPointer { textBuffer in
            Data(textBuffer.prefix(textCount).map { UInt8(bitPattern: $0) })
        }
        return PromptRegionSnapshot(
            cursorX: Int(native.cursor_x),
            cursorY: Int(native.cursor_y),
            cursorPendingWrap: native.cursor_pending_wrap,
            complete: native.complete,
            rows: rows,
            cells: cells,
            text: text
        )
    }
}

extension Notification.Name {
    static let socketListenerDidStart = Notification.Name("cmux.socketListenerDidStart")
    static let terminalSurfaceDidBecomeReady = Notification.Name("cmux.terminalSurfaceDidBecomeReady")
    static let terminalSurfaceHostedViewDidMoveToWindow = Notification.Name("cmux.terminalSurfaceHostedViewDidMoveToWindow")
    static let mainWindowContextsDidChange = Notification.Name("cmux.mainWindowContextsDidChange")
    static let browserDownloadEventDidArrive = Notification.Name("cmux.browserDownloadEventDidArrive")
}

/// Pure validation for the `--cwd` flag on `new-split` / `new-pane`
/// (socket methods `surface.split` / `pane.create`).
///
/// Kept free of any TerminalController/AppKit state so it is exercisable from
/// `c11LogicTests` without launching the app. The socket handler adapts the
/// `Outcome` onto its result envelope.
enum CwdParamResolution {
    /// The result of validating a raw `cwd` param value.
    enum Outcome: Equatable {
        /// No cwd supplied (or the `inherit` keyword): use the workspace's
        /// new-surface rule (workspace root → source surface cwd → $HOME,
        /// `Workspace.newSurfaceWorkingDirectory`).
        case inherit
        /// A validated, absolute, existing directory path to spawn the shell in.
        case path(String)
        /// The supplied value is unusable; `code`/`message` map to the socket
        /// error envelope, `path` is the offending standardized path when known.
        case invalid(code: String, message: String, path: String?)
    }

    /// Validate a raw `cwd` param value (as received off the socket / CLI).
    ///
    /// - A missing value, a non-string, an empty string, or the literal
    ///   `"inherit"` (case-insensitive) → `.inherit`.
    /// - A non-empty string → tilde-expanded + standardized, then required to be
    ///   absolute, to exist, and to be a directory. Any failure → `.invalid`
    ///   so the spawn never silently lands in $HOME.
    static func resolve(_ raw: Any?) -> Outcome {
        guard let raw else { return .inherit }
        guard let rawStr = raw as? String else {
            return .invalid(code: "invalid_params", message: "cwd must be a string", path: nil)
        }
        let trimmed = rawStr.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "inherit" {
            return .inherit
        }
        let expandedPath = NSString(string: trimmed).expandingTildeInPath
        let resolvedPath = NSString(string: expandedPath).standardizingPath
        guard resolvedPath.hasPrefix("/") else {
            return .invalid(code: "invalid_params", message: "cwd must be an absolute path: \(resolvedPath)", path: resolvedPath)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedPath, isDirectory: &isDir) else {
            return .invalid(code: "not_found", message: "cwd directory not found: \(resolvedPath)", path: resolvedPath)
        }
        guard isDir.boolValue else {
            return .invalid(code: "invalid_params", message: "cwd is not a directory: \(resolvedPath)", path: resolvedPath)
        }
        return .path(resolvedPath)
    }
}

/// Existing-tab launch composition. Bodies are staged by the worker; the
/// legacy non-Claude post-boot rail now carries only a short file instruction.
enum DefaultAgentLaunchComposition: Equatable {
    typealias Plan = LaunchPromptDelivery.Plan

    static func plan(
        agent: AgentType,
        bareCommand: String,
        cwd: String?,
        promptFilePath: String?
    ) -> Plan {
        let delivery: AgentPromptDelivery
        if let declared = AgentRegistry.shared.manifest(for: agent)?.launch.promptDelivery, case .env = declared {
            // Read from the environment at boot, so there is no ready state to wait for.
            delivery = declared
        } else {
            delivery = agent == .claudeCode ? .positional : .postBoot
        }
        let plan = LaunchPromptDelivery.compose(
            command: bareCommand,
            delivery: delivery,
            promptFilePath: promptFilePath
        )
        guard let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return plan }
        return Plan(launchLine: "cd \(DefaultAgentResolver.shellQuote(cwd)) && \(plan.launchLine)",
                    delayedPrompt: plan.delayedPrompt)
    }
}

/// One socket request, carried explicitly across worker → main hops. Never a
/// process-wide stack: overlapping connections must not lend each other focus.
final class SocketCommandContext: @unchecked Sendable {
    static let threadKey = "com.stage11.c11.socket-request"
    static var current: SocketCommandContext? {
        Thread.current.threadDictionary[threadKey] as? SocketCommandContext
    }
    let method: String
    let allowsFocus: Bool
    let callerPanelId: UUID?
    let callerTTYDevice: UInt32?
    let callerPID: pid_t?
    let hcInventory: HCInventorySnapshot?
    /// The terminal/root/peer births proven by local HC admission.
    let verifiedHCTerminal: HCVerifiedTerminal?
    /// C11H-228: the verified caller's machine when the request came through
    /// the machine relay; `c11 show` reads the caller's files there. Set only
    /// by the relay executor, never from params.
    var relayMachine: String?
    /// C11H-359 (L3): the link that verified the relayed caller (its shard's
    /// session, machine and secret id). `c11 show` reads through this link
    /// only. Set only by the relay executor, never from params.
    var relayLink: C11RelayLinkRef?
    /// C11H-371: what a relayed read may see (the verified caller's panel and
    /// the workspace that holds it). Read handlers keep their reply inside it.
    /// Set only by the relay executor, never from params; nil for local calls.
    var relayReadScope: C11RelayPolicy.ReadScope?
    var blockedTarget: UUID?
    /// A command-palette session adopts the request that drives it (a simulated
    /// shortcut, a debug call). Once adopted, the operator-only wrappers around
    /// palette actions keep this context, so the selection setter still refuses
    /// and attributes the action. Operator-driven sessions never carry one.
    var holdsOperatorWrappers = false

    init(method: String, allowsFocus: Bool, callerPanelId: UUID? = nil, callerTTYDevice: UInt32? = nil,
         callerPID: pid_t? = nil, hcInventory: HCInventorySnapshot? = nil,
         verifiedHCTerminal: HCVerifiedTerminal? = nil) {
        self.method = method
        self.allowsFocus = allowsFocus
        self.callerPanelId = callerPanelId
        self.callerTTYDevice = callerTTYDevice
        self.callerPID = callerPID
        self.hcInventory = hcInventory
        self.verifiedHCTerminal = verifiedHCTerminal
    }

    /// The origin of the palette session now running, or nil when an operator drives it.
    /// Call where a session accepts a submission or saves one to replay later.
    @discardableResult
    static func adoptForPaletteSession() -> SocketCommandContext? {
        guard let context = current else { return nil }
        context.holdsOperatorWrappers = true
        return context
    }

    static func withContext<T>(_ context: SocketCommandContext?, _ body: () throws -> T) rethrows -> T {
        if context == nil, current?.holdsOperatorWrappers == true { return try body() }
        let prior = current
        if let context { Thread.current.threadDictionary[threadKey] = context }
        else { Thread.current.threadDictionary.removeObject(forKey: threadKey) }
        defer {
            if let prior { Thread.current.threadDictionary[threadKey] = prior }
            else { Thread.current.threadDictionary.removeObject(forKey: threadKey) }
        }
        return try body()
    }

    static var blockedMessage: String {
        String(localized: "socket.error.workspaceSwitchBlocked", defaultValue: "Agents cannot change the operator's workspace. Raise a flag if you need the operator to switch; background panels remain fully drivable.")
    }
}

/// Unix socket-based controller for programmatic terminal control
/// Allows automated testing and external control of terminal tabs
/// The one way c11 brings itself in front of the operator's other apps on the
/// paths a socket request can reach. A seam: tests count calls instead of
/// activating the test process.
@MainActor
enum C11AppActivation {
    static var activateApp: @MainActor () -> Void = {
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
    }
}

/// C11-724: windows a socket request opens. They never activate c11 or take
/// the key window; only `focus_window` and `window.focus` bring c11 forward.
/// A seam: tests watch it instead of opening the Settings window.
@MainActor
enum SocketWindowPresenter {
    static var showSettings: @MainActor (SettingsNavigationTarget?) -> Void = {
        SettingsWindowController.shared.showWithoutTakingFocus(navigationTarget: $0)
    }
}

@MainActor
class TerminalController {
    struct SocketListenerHealth: Sendable {
        let isRunning: Bool
        let acceptLoopAlive: Bool
        let socketPathMatches: Bool
        let socketPathExists: Bool

        var failureSignals: [String] {
            var signals: [String] = []
            if !isRunning { signals.append("not_running") }
            if !acceptLoopAlive { signals.append("accept_loop_dead") }
            if !socketPathMatches { signals.append("socket_path_mismatch") }
            if !socketPathExists { signals.append("socket_missing") }
            return signals
        }

        var isHealthy: Bool {
            failureSignals.isEmpty
        }
    }

    static let shared = TerminalController()

    /// Set by `AppDelegate.applicationShouldTerminate` /
    /// `applicationWillTerminate` / `persistSessionForUpdateRelaunch` and
    /// read by `system.ping`. The `c11 claude-hook session-end` CLI queries
    /// this to decide whether to skip the surface-metadata clear during a
    /// c11 shutdown — see `SessionEndShutdownPolicy` for the rationale.
    /// Plain `var`: read and write are both on the main actor.
    var isTerminatingApp: Bool = false

    func setIsTerminatingApp(_ value: Bool) {
        isTerminatingApp = value
    }

    // Empty until `start(...)` binds. Initializing to the stable default would
    // make `stop()` unlink that shared path even in a never-started controller
    // — the C11-105 production unlink mechanism. See `stop()` for the matching
    // empty-path guard.
    nonisolated(unsafe) var socketPath = ""
    // `system.capabilities` runs on socket workers. This mirror is guarded by
    // `listenerStateLock` so that handler never reads the main-actor property.
    private nonisolated(unsafe) var capabilitiesAccessModeRawValue = SocketControlMode.c11Only.rawValue
    private nonisolated(unsafe) var serverSocket: Int32 = -1
    private nonisolated(unsafe) var isRunning = false
    private nonisolated(unsafe) var acceptLoopAlive = false
    private nonisolated(unsafe) var activeAcceptLoopGeneration: UInt64 = 0
    private nonisolated(unsafe) var nextAcceptLoopGeneration: UInt64 = 0
    private nonisolated(unsafe) var pendingAcceptLoopRearmGeneration: UInt64?
    private nonisolated(unsafe) var pendingAcceptLoopResumeGeneration: UInt64?
    private nonisolated(unsafe) var listenerStartInProgress = false
    private nonisolated let listenerStateLock = NSLock()
    private nonisolated let initialRestoreLock = NSLock()
    private nonisolated(unsafe) var initialRestoreReady = true
    private struct StartupShellReports {
        var preferredWorkspaceId: UUID
        var ttyName: String?
        var shellState: Workspace.PanelShellActivityState?
    }
    private nonisolated(unsafe) var startupShellReports: [UUID: StartupShellReports] = [:]

    /// Retain the bundled shells' one-shot reports without consulting the partial
    /// graph. Repeated reports coalesce by tab; readiness and enqueue share a lock.
    nonisolated func deferStartupShellReport(command: String, args: String) -> Bool {
        let parsed = Self.parseOptionsStatic(args)
        guard let scope = Self.explicitSocketScope(options: parsed.options),
              let value = parsed.positional.first, !value.isEmpty else { return false }
        let state = command == "report_shell_state" ? Self.parseReportedShellActivityState(value) : nil
        guard command == "report_tty" || state != nil else { return false }
        initialRestoreLock.lock()
        defer { initialRestoreLock.unlock() }
        guard !initialRestoreReady else { return false }
        var report = startupShellReports[scope.panelId]
            ?? StartupShellReports(preferredWorkspaceId: scope.workspaceId)
        report.preferredWorkspaceId = scope.workspaceId
        if command == "report_tty" { report.ttyName = value }
        else { report.shellState = state }
        startupShellReports[scope.panelId] = report
        return true
    }

    #if DEBUG
    nonisolated var debugDeferredStartupReportCount: Int {
        initialRestoreLock.lock()
        defer { initialRestoreLock.unlock() }
        return startupShellReports.values.reduce(0) {
            $0 + ($1.ttyName == nil ? 0 : 1) + ($1.shellState == nil ? 0 : 1)
        }
    }
    #endif

    /// Workers read only this synchronized bit, never the partially installed graph.
    nonisolated var isInitialSessionRestoreReady: Bool {
        initialRestoreLock.lock()
        defer { initialRestoreLock.unlock() }
        return initialRestoreReady
    }

    func setInitialSessionRestoreReady(_ ready: Bool) {
        initialRestoreLock.lock()
        initialRestoreReady = ready
        let reports = ready ? startupShellReports : [:]
        if ready { startupShellReports.removeAll() }
        initialRestoreLock.unlock()

        // Already on main with the complete graph. Apply before yielding to any
        // newly accepted worker's main.async update, so older state cannot win.
        // Do not seed the worker dedupe cache here: a newer report may already
        // have reached that cache off-main while this batch is being drained.
        HCBackendComposition.shared.setInitialRestoreReady(ready)
        for (panelId, report) in reports {
            if let ttyName = report.ttyName {
                applyReportedTTY(ttyName, panelId: panelId, preferredWorkspaceId: report.preferredWorkspaceId)
            }
            if let state = report.shellState,
               let located = AppDelegate.shared?.workspaceContainingPanel(
                   panelId: panelId, preferredWorkspaceId: report.preferredWorkspaceId
               ) {
                located.workspaceManager.updateSurfaceShellActivity(
                    workspaceId: located.workspace.id, surfaceId: panelId, state: state
                )
            }
        }
    }

    nonisolated var isListeningForStartupRestore: Bool {
        withListenerState { isRunning && serverSocket >= 0 }
    }

    nonisolated static var sessionNotReadyMessage: String {
        String(localized: "socket.error.sessionNotReady", defaultValue: "Session restoration is still in progress. Try again shortly.")
    }
    private var clientHandlers: [Int32: Thread] = [:]
    var workspaceManager: WorkspaceManager?
    var accessMode: SocketControlMode = .c11Only {
        didSet { withListenerState { capabilitiesAccessModeRawValue = accessMode.rawValue } }
    }
    /// The password that password mode checks `auth` / `auth.login` against.
    private nonisolated let socketPasswordSource: SocketControlPasswordStore.Source
    private let myPid = getpid()
    private nonisolated static let socketListenBacklog: Int32 = 128
    private nonisolated static let acceptFailureBaseBackoffMs = 10
    private nonisolated static let acceptFailureMaxBackoffMs = 5_000
    private nonisolated static let acceptFailureMinimumRearmDelayMs = 100
    private nonisolated static let acceptFailureRearmThreshold = 50
    private nonisolated static let socketProbePollTimeoutMs: Int32 = 100
    private nonisolated static let socketProbePollAttempts = 3
    private nonisolated static let socketProbePollRetryBackoffUs: useconds_t = 50_000
    private nonisolated static let socketListenerFailureCaptureCooldown: TimeInterval = 60
    private nonisolated static let socketListenerFailureCaptureLock = NSLock()
    private nonisolated(unsafe) static var socketListenerFailureLastCapturedAt: [String: Date] = [:]
    private nonisolated static let unixSocketPathMaxLength: Int = {
        var addr = sockaddr_un()
        // Reserve one byte for the null terminator.
        return MemoryLayout.size(ofValue: addr.sun_path) - 1
    }()

    private struct ListenerStateSnapshot {
        let socketPath: String
        let capabilitiesAccessModeRawValue: String
        let serverSocket: Int32
        let isRunning: Bool
        let acceptLoopAlive: Bool
        let activeGeneration: UInt64
        let pendingRearmGeneration: UInt64?
        let pendingResumeGeneration: UInt64?
        let listenerStartInProgress: Bool
    }

    enum AcceptFailureRecoveryAction: Equatable {
        case retryImmediately
        case resumeAfterDelay(delayMs: Int)
        case rearmAfterDelay(delayMs: Int)

        var delayMs: Int {
            switch self {
            case .retryImmediately:
                return 0
            case .resumeAfterDelay(let delayMs), .rearmAfterDelay(let delayMs):
                return delayMs
            }
        }

        var debugLabel: String {
            switch self {
            case .retryImmediately:
                return "retry_immediately"
            case .resumeAfterDelay:
                return "resume_after_delay"
            case .rearmAfterDelay:
                return "rearm_after_delay"
            }
        }
    }

    private enum SocketBindAttemptResult {
        case success(path: String)
        case pathTooLong(path: String)
        case failure(path: String, stage: String, errnoCode: Int32)
        /// A live peer is already accepting connections on this path; refusing to
        /// unlink it (C11-155). The caller must rebind elsewhere, never stomp.
        case peerAlive(path: String)
    }

    static let focusIntentV1Commands: Set<String> = [
        "focus_window",
        "select_workspace",
        "focus_surface",
        "focus_pane",
        "focus_surface_by_panel",
        "focus_webview",
        "focus_notification",
        "activate_app"
    ]

    static let focusIntentV2Methods: Set<String> = [
        "window.focus",
        "workspace.select",
        "workspace.group.focus",
        "workspace.next",
        "workspace.previous",
        "workspace.last",
        "history.back",
        "history.forward",
        "panel.focus",
        "area.focus",
        "area.last",
        "browser.focus_webview",
        "browser.focus",
        "browser.panel.switch",
        "debug.command_palette.toggle",
        "debug.notification.focus",
        "debug.app.activate",
        "feed.open"
    ]

    /// These commands explicitly move focus to a window. Other socket focus
    /// intents may change c11's selected surface or workspace, but must not
    /// activate the app or raise a window as a side effect. A handler that
    /// opens a window after an async hop (the request scope is gone by then)
    /// opens it through `SocketWindowPresenter` (C11-724).
    nonisolated private static let socketWindowActivationIntentMethods: Set<String> = [
        "focus_window",
        "window.focus"
    ]

    // C11-159: widened private->internal so per-domain socket handler
    // extensions in Sources/SocketHandlers/ can name this type. Module-internal
    // only (app target, no library API surface). See DX-5 widening inventory.
    // C11-337: the raw value IS the ref prefix. Canonical prefixes are
    // `area:N` and `panel:N`; `pane:N` / `tab:N` / `surface:N` stay accepted on
    // input via `LegacyWireAliases.canonicalHandle`. The ordinal counter is per
    // kind, so `panel:N`, `tab:N` and `surface:N` are the same handle.
    enum V2HandleKind: String, CaseIterable {
        case window
        case workspace
        case workspaceGroup = "workspace_group"
        case pane = "area"
        case surface = "panel"
    }

    var v2NextHandleOrdinal: [V2HandleKind: Int] = [
        .window: 1,
        .workspace: 1,
        .pane: 1,
        .surface: 1,
    ]
    var v2RefByUUID: [V2HandleKind: [UUID: String]] = [
        .window: [:],
        .workspace: [:],
        .pane: [:],
        .surface: [:],
    ]
    var v2UUIDByRef: [V2HandleKind: [String: UUID]] = [
        .window: [:],
        .workspace: [:],
        .pane: [:],
        .surface: [:],
    ]

    /// C11H-23: where durable panel numbers come from (tests inject one).
    var panelAllocations: PanelAllocationRegistry = .shared
    /// C11H-23: the registry number each cached `panel:N` ref was built from.
    private var v2CachedPanelNumbers: [UUID: Int] = [:]

    // Handle maps are process-lifetime tombstones: closing/moving an object
    // never frees its ordinal for reuse. Lifecycle hooks register new objects;
    // only the initial, complete startup graph needs a full walk.
    private var v2DidSeedKnownRefs = false

    /// C11-576: the minted refs, readable off main. Updated beside the ref
    /// maps (same main-actor turns), so the socket worker can refuse a ref this
    /// process never minted without a main hop.
    nonisolated let v2KnownRefs = V2KnownRefSet()
#if DEBUG
    private(set) var debugKnownRefSeedCount = 0
#endif

    struct V2BrowserElementRefEntry {
        let surfaceId: UUID
        let selector: String
    }

    struct V2BrowserPendingDialog {
        let type: String
        let message: String
        let defaultText: String?
        let responder: (_ accept: Bool, _ text: String?) -> Void
    }

    final class V2BrowserUndefinedSentinel {}

    static let v2BrowserEvalEnvelopeTypeKey = "__cmux_t"
    static let v2BrowserEvalEnvelopeValueKey = "__cmux_v"
    static let v2BrowserEvalEnvelopeTypeUndefined = "undefined"
    static let v2BrowserEvalEnvelopeTypeValue = "value"

    // MARK: - C11-209 browser await bounds

    /// Upper bound on any browser command's caller-supplied `timeout_ms`.
    ///
    /// Browser JS awaits run inside a main-queue drain (`v2MainSync`), so the
    /// requested timeout is a direct multiplier on how long the socket control
    /// plane and the UI can be held. It was previously lower-bounded only, which
    /// made a single typo'd parameter an unbounded outage. 120 s sits above the
    /// longest timeout observed in the 2026-08-12 incident fleet (60 s), so it
    /// truncates nothing real.
    ///
    /// Note `browser.wait` adds a 1 s Swift-side grace over the JS-side timer
    /// (`v2WaitForBrowserCondition`), so its worst-case hold is 121 s, not 120 s.
    nonisolated static let v2BrowserMaxTimeoutMs = 120_000

    nonisolated static let v2BrowserDefaultWaitTimeoutMs = 5_000

    nonisolated static func v2ClampBrowserTimeoutMs(_ raw: Int) -> Int {
        min(max(1, raw), v2BrowserMaxTimeoutMs)
    }

    /// Message returned when a browser JS command targets a `WKWebView` that has
    /// never been asked to load a document. Such a view has no web process, so
    /// `evaluateJavaScript`'s completion handler is never invoked and the await
    /// would burn its full timeout holding main. See C11-209.
    nonisolated static let v2BrowserNoDocumentMessage =
        "Browser panel has not loaded a document; navigate first (c11 browser goto <url>)."

    /// Same condition, but the surface does have a target URL — a load was asked
    /// for and withheld. Reachable when the insecure-HTTP prompt is pending, when
    /// a remote-workspace proxy endpoint has not resolved yet, or on a hibernated
    /// surface. "Navigate first" would be wrong advice there.
    nonisolated static func v2BrowserNavigationWithheldMessage(url: String) -> String {
        "Navigation to \(url) was requested but no load has been issued yet — "
            + "check the insecure-HTTP prompt, a pending remote-workspace proxy, or a hibernated panel."
    }

    /// True when a JS eval against this view can expect a completion handler.
    ///
    /// A view that is not a `CmuxWebView` is reported as loaded: the guard may
    /// then fail to avoid a wedge, but it can never invent a failure on a view
    /// that would have worked.
    nonisolated static func v2BrowserWebViewHasIssuedLoad(_ webView: WKWebView) -> Bool {
        (webView as? CmuxWebView)?.hasIssuedLoad ?? true
    }

    var v2BrowserNextElementOrdinal: Int = 1
    var v2BrowserElementRefs: [String: V2BrowserElementRefEntry] = [:]
    var v2BrowserFrameSelectorBySurface: [UUID: String] = [:]
    var v2BrowserInitScriptsBySurface: [UUID: [String]] = [:]
    var v2BrowserInitStylesBySurface: [UUID: [String]] = [:]
    var v2BrowserDialogQueueBySurface: [UUID: [V2BrowserPendingDialog]] = [:]
    var v2BrowserDownloadEventsBySurface: [UUID: [[String: Any]]] = [:]
    var v2BrowserUnsupportedNetworkRequestsBySurface: [UUID: [[String: Any]]] = [:]
    let v2BrowserUndefinedSentinel = V2BrowserUndefinedSentinel()
    var browserDownloadObserver: NSObjectProtocol?

    private init(socketPasswordSource: SocketControlPasswordStore.Source = .shipped) {
        self.socketPasswordSource = socketPasswordSource
        // C11-209: `queue: .main` routed this through the main dispatch queue, so
        // the append could not land while a socket command held main in
        // `v2AwaitCallbackPumpingMainRunLoop`. That made this queue the *only*
        // delivery route for `browser.download.wait` and, once the waiter gained a
        // live observer, would have handed the same event out twice — once live,
        // once from the queue on the next call. Append synchronously instead, so
        // the queue is authoritative and the waiter can pop what it observed.
        //
        // Every post site is a WebKit download-delegate callback routed through
        // `BrowserPanel.notifyOnMain`, i.e. already on main, so the synchronous
        // path is the normal one. Anything posting off-main keeps the async hop
        // rather than tripping `assumeIsolated`.
        browserDownloadObserver = NotificationCenter.default.addObserver(
            forName: .browserDownloadEventDidArrive,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let surfaceId = note.userInfo?["surfaceId"] as? UUID,
                  let event = note.userInfo?["event"] as? [String: Any] else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.v2AppendBrowserDownloadEventOnMain(surfaceId: surfaceId, event: event)
                }
                return
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.v2AppendBrowserDownloadEventOnMain(surfaceId: surfaceId, event: event)
            }
        }
    }

    private nonisolated func withListenerState<T>(_ body: () -> T) -> T {
        listenerStateLock.lock()
        defer { listenerStateLock.unlock() }
        return body()
    }

    private nonisolated func listenerStateSnapshot() -> ListenerStateSnapshot {
        withListenerState {
            ListenerStateSnapshot(
                socketPath: socketPath,
                capabilitiesAccessModeRawValue: capabilitiesAccessModeRawValue,
                serverSocket: serverSocket,
                isRunning: isRunning,
                acceptLoopAlive: acceptLoopAlive,
                activeGeneration: activeAcceptLoopGeneration,
                pendingRearmGeneration: pendingAcceptLoopRearmGeneration,
                pendingResumeGeneration: pendingAcceptLoopResumeGeneration,
                listenerStartInProgress: listenerStartInProgress
            )
        }
    }

    nonisolated func activeSocketPath(preferredPath: String) -> String {
        let snapshot = listenerStateSnapshot()
        if snapshot.isRunning || snapshot.acceptLoopAlive || snapshot.listenerStartInProgress || snapshot.serverSocket >= 0 {
            return snapshot.socketPath
        }
        return preferredPath
    }

    /// Test seam: the raw `socketPath` field without any
    /// running/preferred-path fallback. Used by C11-105 regression tests to
    /// assert a never-started controller does not carry a shared default
    /// that `stop()` would unlink.
    var socketPathSnapshot: String {
        withListenerState { socketPath }
    }

    /// Immutable facts needed by `system.capabilities`, captured under the
    /// listener lock so the socket worker never reads main-owned state.
    nonisolated func systemCapabilitiesRuntimeSnapshot() -> (socketPath: String, accessMode: String) {
        let snapshot = listenerStateSnapshot()
        return (snapshot.socketPath, snapshot.capabilitiesAccessModeRawValue)
    }

    /// Test seam: construct a fresh, never-started `TerminalController` whose
    /// fields are at their default-init values. The production code path
    /// always uses `TerminalController.shared`; this exists only so C11-105
    /// regression tests can observe the default state without rebinding the
    /// shared singleton mid-process. Password-mode tests (C11-347) pass a
    /// `socketPasswordSource` so they never read this machine's real password.
    static func makeForTesting(
        socketPasswordSource: SocketControlPasswordStore.Source = .shipped,
        panelAllocations: PanelAllocationRegistry? = nil
    ) -> TerminalController {
        let controller = TerminalController(socketPasswordSource: socketPasswordSource)
        if let panelAllocations { controller.panelAllocations = panelAllocations }
        return controller
    }

    private nonisolated func shouldContinueAcceptLoop(generation: UInt64) -> Bool {
        withListenerState {
            isRunning && generation == activeAcceptLoopGeneration
        }
    }

    nonisolated static func shouldSuppressSocketCommandActivation() -> Bool {
        guard let context = SocketCommandContext.current else { return false }
        return !socketWindowActivationIntentMethods.contains(context.method)
    }

    nonisolated static func socketCommandAllowsInAppFocusMutations() -> Bool {
        allowsInAppFocusMutationsForActiveSocketCommand()
    }

    private nonisolated static func allowsInAppFocusMutationsForActiveSocketCommand() -> Bool {
        SocketCommandContext.current?.allowsFocus ?? false
    }

    private func socketCommandAllowsInAppFocusMutations() -> Bool {
        Self.allowsInAppFocusMutationsForActiveSocketCommand()
    }

    func v2FocusAllowed(requested: Bool = true) -> Bool {
        requested && socketCommandAllowsInAppFocusMutations()
    }

    func v2MaybeFocusWindow(for workspaceManager: WorkspaceManager) {
        guard socketCommandAllowsInAppFocusMutations(),
              let windowId = v2ResolveWindowId(workspaceManager: workspaceManager) else { return }
        _ = AppDelegate.shared?.focusMainWindow(windowId: windowId)
        setActiveWorkspaceManager(workspaceManager)
    }

    func v2MaybeSelectWorkspace(_ workspaceManager: WorkspaceManager, workspace: Workspace) {
        guard socketCommandAllowsInAppFocusMutations() else { return }
        if workspaceManager.selectedWorkspaceId != workspace.id {
            workspaceManager.selectWorkspace(workspace)
        }
    }

    nonisolated static func socketCommandAllowsInAppFocusMutations(commandKey: String, isV2: Bool) -> Bool {
        if isV2 {
            return focusIntentV2Methods.contains(LegacyWireAliases.canonicalMethod(commandKey))
        }
        return focusIntentV1Commands.contains(commandKey)
    }

    nonisolated func withSocketCommandPolicy<T>(commandKey: String, isV2: Bool, _ body: () -> T) -> T {
        // Reuse the request object installed at dispatch, including its denial result.
        if let context = SocketCommandContext.current, context.method == commandKey {
            return body()
        }
        let context = SocketCommandContext(
            method: commandKey,
            allowsFocus: Self.socketCommandAllowsInAppFocusMutations(commandKey: commandKey, isV2: isV2),
            callerPanelId: SocketCommandContext.current?.callerPanelId,
            callerTTYDevice: SocketCommandContext.current?.callerTTYDevice,
            callerPID: SocketCommandContext.current?.callerPID,
            hcInventory: SocketCommandContext.current?.hcInventory,
            verifiedHCTerminal: SocketCommandContext.current?.verifiedHCTerminal
        )
        // A relayed request stays relayed across the rebuild (C11H-359).
        context.relayMachine = SocketCommandContext.current?.relayMachine
        context.relayLink = SocketCommandContext.current?.relayLink
        // C11H-371: a relayed read stays scoped across the rebuild.
        context.relayReadScope = SocketCommandContext.current?.relayReadScope
        return SocketCommandContext.withContext(context, body)
    }

#if DEBUG
    static func debugSocketCommandPolicySnapshot(
        commandKey: String,
        isV2: Bool
    ) -> (insideSuppressed: Bool, insideAllowsFocus: Bool, outsideSuppressed: Bool, outsideAllowsFocus: Bool) {
        var insideSuppressed = false
        var insideAllowsFocus = false
        _ = Self.shared.withSocketCommandPolicy(commandKey: commandKey, isV2: isV2) {
            insideSuppressed = Self.shouldSuppressSocketCommandActivation()
            insideAllowsFocus = Self.socketCommandAllowsInAppFocusMutations()
            return 0
        }
        return (
            insideSuppressed: insideSuppressed,
            insideAllowsFocus: insideAllowsFocus,
            outsideSuppressed: Self.shouldSuppressSocketCommandActivation(),
            outsideAllowsFocus: Self.socketCommandAllowsInAppFocusMutations()
        )
    }
#endif

    nonisolated static func shouldReplaceStatusEntry(
        current: SidebarStatusEntry?,
        key: String,
        value: String,
        icon: String?,
        color: String?,
        url: URL?,
        priority: Int,
        format: SidebarMetadataFormat
    ) -> Bool {
        guard let current else { return true }
        // Tier 1 Phase 3: a stale-from-restart entry must always yield to the
        // first real write, even if the payload is identical. Without this,
        // an agent that re-announces the same status (common idempotent
        // pattern) would never clear the stale marker.
        if current.staleFromRestart { return true }
        return current.key != key ||
            current.value != value ||
            current.icon != icon ||
            current.color != color ||
            current.url != url ||
            current.priority != priority ||
            current.format != format
    }

    nonisolated static func shouldReplaceMetadataBlock(
        current: SidebarMetadataBlock?,
        key: String,
        markdown: String,
        priority: Int
    ) -> Bool {
        guard let current else { return true }
        return current.key != key || current.markdown != markdown || current.priority != priority
    }

    nonisolated static func shouldReplaceProgress(
        current: SidebarProgressState?,
        value: Double,
        label: String?
    ) -> Bool {
        guard let current else { return true }
        return current.value != value || current.label != label
    }

    nonisolated static func shouldReplaceGitBranch(
        current: SidebarGitBranchState?,
        branch: String,
        isDirty: Bool
    ) -> Bool {
        guard let current else { return true }
        return current.branch != branch || current.isDirty != isDirty
    }

    nonisolated static func shouldReplacePullRequest(
        current: SidebarPullRequestState?,
        number: Int,
        label: String,
        url: URL,
        status: SidebarPullRequestStatus,
        branch: String?,
        checks: SidebarPullRequestChecksStatus?
    ) -> Bool {
        guard let current else { return true }
        let normalizedBranch = branch?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveBranch: String? = {
            if let normalizedBranch, !normalizedBranch.isEmpty {
                return normalizedBranch
            }
            guard current.number == number,
                  current.label == label,
                  current.url == url,
                  current.status == status else {
                return nil
            }
            return current.branch
        }()
        let effectiveChecks: SidebarPullRequestChecksStatus? = {
            if let checks {
                return checks
            }
            guard current.number == number,
                  current.label == label,
                  current.url == url,
                  current.status == status else {
                return nil
            }
            return current.checks
        }()
        return current.number != number
            || current.label != label
            || current.url != url
            || current.status != status
            || current.branch != effectiveBranch
            || current.checks != effectiveChecks
    }

    nonisolated static func shouldReplacePorts(current: [Int]?, next: [Int]) -> Bool {
        let currentSorted = Array(Set(current ?? [])).sorted()
        let nextSorted = Array(Set(next)).sorted()
        return currentSorted != nextSorted
    }

    private struct SocketPanelKey: Hashable {
        let workspaceId: UUID
        let panelId: UUID
    }

    final class SocketFastPathState: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.stage11.c11.socket-fast-path")
        private var lastReportedDirectories: [SocketPanelKey: String] = [:]
        private var lastReportedShellStates: [SocketPanelKey: Workspace.PanelShellActivityState] = [:]
        private let maxTrackedDirectories = 4096
        private let maxTrackedShellStates = 4096

        func shouldPublishDirectory(workspaceId: UUID, panelId: UUID, directory: String) -> Bool {
            let key = SocketPanelKey(workspaceId: workspaceId, panelId: panelId)
            return queue.sync {
                if lastReportedDirectories[key] == directory {
                    return false
                }
                if lastReportedDirectories.count >= maxTrackedDirectories {
                    lastReportedDirectories.removeAll(keepingCapacity: true)
                }
                lastReportedDirectories[key] = directory
                return true
            }
        }

        /// A shell-state report publishes only what it changes; a repeated
        /// prompt still changes when the prompt was last empty (C11H-272).
        func shellActivityPublish(
            workspaceId: UUID,
            panelId: UUID,
            state: Workspace.PanelShellActivityState
        ) -> ShellActivityPublish {
            let key = SocketPanelKey(workspaceId: workspaceId, panelId: panelId)
            return queue.sync {
                if lastReportedShellStates[key] == state {
                    return state == .promptIdle ? .repeatedPrompt : .unchanged
                }
                if lastReportedShellStates.count >= maxTrackedShellStates {
                    lastReportedShellStates.removeAll(keepingCapacity: true)
                }
                lastReportedShellStates[key] = state
                return .changed
            }
        }
    }

    /// C11H-272: what one `report_shell_state` changes. A repeated prompt is
    /// news too: it is the latest moment the prompt was empty (an empty Return
    /// or Ctrl-C at the prompt), which a resume into a live shell waits for.
    /// A repeated `running` says nothing new.
    enum ShellActivityPublish: Equatable {
        case changed
        case repeatedPrompt
        case unchanged
    }

    /// Test seam: the workspace a shell report's panel lives in. Nil in production.
    nonisolated(unsafe) static var shellReportWorkspaceForTesting: (@MainActor (UUID) -> Workspace?)?

    /// The workspace a shell report or kick targets, found from its panel:
    /// the shells send the panel id in `--tab` too (C11-171).
    @MainActor static func shellReportWorkspace(panelId: UUID, preferredWorkspaceId: UUID) -> Workspace? {
        if let lookup = shellReportWorkspaceForTesting { return lookup(panelId) }
        return AppDelegate.shared?.workspaceContainingPanel(panelId: panelId, preferredWorkspaceId: preferredWorkspaceId)?.workspace
    }

    /// The app half of a scoped `report_shell_state`, from the socket worker.
    /// A changed state or a repeated prompt hops to main once; the setter does
    /// only the prompt-time assignment for a repeat. `kickAgent` is the
    /// prompt's detector kick (`--agent-kick`), carried by the same report so a
    /// prompt costs the shell one write (C11H-272).
    nonisolated static func dispatchShellActivityReport(
        scope: (workspaceId: UUID, panelId: UUID),
        state: Workspace.PanelShellActivityState,
        kickAgent: Bool
    ) {
        let publish = socketFastPathState.shellActivityPublish(
            workspaceId: scope.workspaceId, panelId: scope.panelId, state: state)
        guard publish != .unchanged || kickAgent else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let workspace = shellReportWorkspace(panelId: scope.panelId,
                                                           preferredWorkspaceId: scope.workspaceId) else { return }
                if publish != .unchanged {
                    workspace.updatePanelShellActivityState(panelId: scope.panelId, state: state)
                }
                if kickAgent { AgentDetector.shared.kick(workspaceId: workspace.id, panelId: scope.panelId) }
            }
        }
    }

    static let socketFastPathState = SocketFastPathState()
    nonisolated static func explicitSocketScope(
        options: [String: String]
    ) -> (workspaceId: UUID, panelId: UUID)? {
        guard let workspaceRaw = options["tab"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !workspaceRaw.isEmpty,
              let panelRaw = (options["panel"] ?? options["surface"])?.trimmingCharacters(in: .whitespacesAndNewlines),
              !panelRaw.isEmpty,
              let workspaceId = UUID(uuidString: workspaceRaw),
              let panelId = UUID(uuidString: panelRaw) else {
            return nil
        }
        return (workspaceId, panelId)
    }

    /// Resolve the (workspace, surface) a shell-activity report actually targets.
    ///
    /// C11-171: shell integration reports `report_shell_state <state>
    /// --tab=$CMUX_TAB_ID --panel=$CMUX_PANEL_ID`, and `CMUX_TAB_ID` is a legacy
    /// alias for the **surface** uuid (see `GhosttyTerminalView` env injection) —
    /// NOT the workspace. So the workspace must be looked up from the panel, never
    /// trusted from `--tab`. `--panel` is always the authoritative surface.
    ///
    /// `workspaceForPanel` maps a panel/surface uuid to its owning workspace uuid
    /// (nil when the panel does not resolve to a live workspace). Backed by
    /// `AppDelegate.workspaceContainingPanel(...)` at the call site; injected as a
    /// closure so the resolution contract is unit-testable off-host.
    nonisolated static func resolveShellActivityTarget(
        panelId: UUID,
        workspaceForPanel: (UUID) -> UUID?
    ) -> (workspaceId: UUID, panelId: UUID)? {
        guard let workspaceId = workspaceForPanel(panelId) else { return nil }
        return (workspaceId, panelId)
    }

    /// C11-171: agent-reportable canonical keys that a `set_status` fast-path
    /// write mirrors into the evented `SurfaceMetadataStore` (at the `.explicit`
    /// tier), so the canonical last-updated `ts` is recorded (TEL-1) and a
    /// `metadata.changed` event fires for the SPEC-evented keys (EVT-2).
    /// Arbitrary display-only chips (e.g. "build", "deploy") are not canonical
    /// and stay in the tab-scoped sidebar store only.
    nonisolated static let sidebarMirrorCanonicalKeys: Set<String> = [
        MetadataKey.status,
        MetadataKey.task,
        MetadataKey.role,
        MetadataKey.model,
        MetadataKey.progress
    ]

    /// Returns the canonical `SurfaceMetadataStore` key a `set_status` write
    /// should mirror to, or nil when the key is a non-canonical display chip.
    nonisolated static func sidebarStatusCanonicalMirrorKey(_ key: String) -> String? {
        sidebarMirrorCanonicalKeys.contains(key) ? key : nil
    }

    /// Resolve the surface a workspace-scoped sidebar write mirrors its canonical
    /// value onto: the explicit surface when it belongs to the tab, else the
    /// tab's focused surface. Called from the same main-queue blocks that already
    /// mutate `tab` state, so it stays non-isolated to match those call sites.
    static func sidebarMirrorSurface(workspace: Workspace, explicit: UUID?) -> UUID? {
        if let explicit, workspace.panels[explicit] != nil { return explicit }
        return workspace.focusedPanelId
    }

    nonisolated static func normalizeReportedDirectory(_ directory: String) -> String {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return directory }
        if trimmed.hasPrefix("file://"), let url = URL(string: trimmed), !url.path.isEmpty {
            return url.path
        }
        return trimmed
    }

    nonisolated static func normalizedExportedScreenPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed),
           url.isFileURL,
           !url.path.isEmpty {
            return url.path
        }
        return trimmed.hasPrefix("/") ? trimmed : nil
    }

    nonisolated static func shouldRemoveExportedScreenFile(
        fileURL: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> Bool {
        let standardizedFile = fileURL.standardizedFileURL
        let temporary = temporaryDirectory.standardizedFileURL
        return standardizedFile.path.hasPrefix(temporary.path + "/")
    }

    nonisolated static func shouldRemoveExportedScreenDirectory(
        fileURL: URL,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) -> Bool {
        let directory = fileURL.deletingLastPathComponent().standardizedFileURL
        let temporary = temporaryDirectory.standardizedFileURL
        return directory.path.hasPrefix(temporary.path + "/")
    }

    nonisolated static func parseReportedShellActivityState(
        _ rawState: String
    ) -> Workspace.PanelShellActivityState? {
        switch rawState.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "prompt", "idle":
            return .promptIdle
        case "running", "busy", "command":
            return .commandRunning
        case "unknown", "clear":
            return .unknown
        default:
            return nil
        }
    }

    nonisolated static func parseReportedAgentActivity(
        _ rawActivity: String
    ) -> SidebarActivityState? {
        switch rawActivity.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "working":
            return .working
        case "idle":
            return .idle
        default:
            return nil
        }
    }

    /// How a `report_agent_activity` counts for the mailbox gate (the
    /// sidebar treats every report alike):
    /// - `--source=notification`: the agent is waiting on the operator (a
    ///   permission or question prompt), never a turn edge.
    /// - `--pid=<n>`: an explicit turn edge from an interactive agent launch
    ///   (its wrapper's `C11_AGENT_INTERACTIVE_PID`).
    /// - anything else (`--source=headless`, or no PID at all): an agent that
    ///   is never at a prompt. Fails closed for unknown callers.
    nonisolated static func reportedAgentLifecycleSource(
        _ options: [String: String]
    ) -> AgentLifecycleSource {
        switch options["source"]?.lowercased() {
        case "notification": return .inferred
        case "headless": return .headless
        default: return reportedAgentPID(options) != nil ? .reported : .headless
        }
    }

    /// The interactive agent PID a report carries (`--pid=<n>`), if any.
    nonisolated static func reportedAgentPID(_ options: [String: String]) -> pid_t? {
        guard let raw = options["pid"], let pid = pid_t(raw), pid > 1 else { return nil }
        return pid
    }

    #if DEBUG
    /// Set by a test that swaps in its own manager, so the host app's window
    /// activation (`AppDelegate.setActiveMainWindow`) cannot replace it while
    /// the test's main-queue work is still pending.
    var workspaceManagerPinnedForTesting = false
    #endif

    /// Update which window's TabManager receives socket commands.
    /// This is used when the user switches between multiple terminal windows.
    func setActiveWorkspaceManager(_ workspaceManager: WorkspaceManager?) {
        #if DEBUG
        if workspaceManagerPinnedForTesting { return }
        #endif
        self.workspaceManager = workspaceManager
    }

    // MARK: - Process Ancestry Check

    /// Who is on the other end of an accepted connection, read once, at accept.
    ///
    /// The kernel names a peer only while that peer still holds its end. Once it
    /// has closed, `LOCAL_PEERPID`, `LOCAL_PEEREPID`, `LOCAL_PEERUUID` and
    /// `LOCAL_PEERTOKEN` all fail with `ENOTCONN`; `LOCAL_PEERCRED` still
    /// answers, but carries a uid and groups and no process. So `pid` is nil
    /// exactly when the peer closed before this read, and nothing read later can
    /// name it. A half-close (`shutdown(SHUT_WR)`) keeps the peer readable.
    struct AcceptedPeer {
        let pid: pid_t?
        /// The pid with its start time, so a later look at that pid can tell the
        /// same process from one that reused the number.
        let process: MailboxStdinBuffer.AgentProcess?
    }

    /// What the listener does with a connection it has just accepted, before
    /// any worker serves it: nil means the connection is dropped unread.
    ///
    /// macOS refuses socket options on a socket whose peer has already closed
    /// (`setsockopt` fails with `EINVAL`), so a caller that was gone by the
    /// time c11 accepted cannot be made safe to answer and is dropped here, in
    /// every socket mode. In `c11Only`, one that left a command behind was
    /// refused by the caller rule and is logged as one. A caller that closes
    /// after this point is connected for `configureAcceptedClientSocket` and
    /// may be gone for `acceptedPeer`; `serveAcceptedClient` refuses that one.
    nonisolated static func prepareAcceptedSocket(_ socket: Int32, c11Only: @autoclosure () -> Bool) -> AcceptedPeer? {
        guard configureAcceptedClientSocket(socket) else {
            var byte: UInt8 = 0
            // The mode is asked only here, so nothing waits ahead of the peer read.
            if c11Only(), recv(socket, &byte, 1, MSG_PEEK | MSG_DONTWAIT) > 0 {
                // Logs the refusal; there is nobody to send it to.
                _ = HCAdmissionCheck(decision: .notOwned, inventory: nil, stop: .callerUnidentified)
                    .rejectionResponse(command: "", pid: nil)
            }
            return nil
        }
        return acceptedPeer(of: socket)
    }

    nonisolated static func acceptedPeer(of socket: Int32) -> AcceptedPeer {
        var pid: pid_t = 0
        var pidSize = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidSize) == 0, pid > 0 else {
            return AcceptedPeer(pid: nil, process: nil)
        }
        let process = MailboxAgentForeground.processTerminalInfo(pid: pid).map {
            MailboxStdinBuffer.AgentProcess(pid: pid, startTime: $0.startTime)
        }
        return AcceptedPeer(pid: pid, process: process)
    }

    /// Check if `pid` is a descendant of this process by walking the process tree.
    /// `root` stands in for this process in a test.
    func isDescendant(_ pid: pid_t, of root: pid_t? = nil) -> Bool {
        Self.descends(pid, from: root ?? myPid, lookup: Self.processLink)
    }

    /// One process as the ancestry walk sees it.
    struct ProcessLink: Equatable {
        var parent: pid_t
        var startMicroseconds: Int64
    }

    /// Whether `pid` descends from `root`, following parent pids. A parent
    /// always starts before its child, so a "parent" that started later is a
    /// process that took a dead parent's pid, and the walk stops there.
    nonisolated static func descends(_ pid: pid_t, from root: pid_t, lookup: (pid_t) -> ProcessLink?) -> Bool {
        var current = pid
        var link = lookup(pid)
        // Walk up to 128 levels to avoid infinite loops from kernel bugs
        for _ in 0..<128 {
            if current == root {
                return true
            }
            guard current > 1, let child = link, child.parent != current, child.parent >= 0 else {
                return false
            }
            if child.parent == root {
                return true
            }
            guard let parent = lookup(child.parent), parent.startMicroseconds <= child.startMicroseconds else {
                return false
            }
            current = child.parent
            link = parent
        }
        return false
    }

    /// A process's parent pid and start time, from sysctl.
    private nonisolated static func processLink(of pid: pid_t) -> ProcessLink? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        let start = info.kp_proc.p_starttime
        return ProcessLink(parent: info.kp_eproc.e_ppid,
                           startMicroseconds: Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec))
    }

    private nonisolated func socketListenerEventData(
        stage: String,
        errnoCode: Int32? = nil,
        extra: [String: Any] = [:]
    ) -> [String: Any] {
        let snapshot = listenerStateSnapshot()
        var data: [String: Any] = [
            "stage": stage,
            "path": snapshot.socketPath,
            "isRunning": snapshot.isRunning ? 1 : 0,
            "acceptLoopAlive": snapshot.acceptLoopAlive ? 1 : 0,
            "serverSocket": Int(snapshot.serverSocket),
            "activeGeneration": snapshot.activeGeneration
        ]
        if let errnoCode {
            data["errno"] = Int(errnoCode)
            data["errnoDescription"] = String(cString: strerror(errnoCode))
        }
        for (key, value) in extra {
            data[key] = value
        }
        return data
    }

    private nonisolated func reportSocketListenerFailure(
        message: String,
        stage: String,
        errnoCode: Int32? = nil,
        extra: [String: Any] = [:]
    ) {
        let data = socketListenerEventData(stage: stage, errnoCode: errnoCode, extra: extra)
        sentryBreadcrumb(message, category: "socket", data: data)
        guard Self.shouldCaptureSocketListenerFailure(
            message: message,
            stage: stage,
            path: data["path"] as? String ?? "",
            errnoCode: errnoCode
        ) else {
            return
        }
        sentryCaptureError(message, category: "socket", data: data, contextKey: "socket_listener")
    }

    private nonisolated static func shouldCaptureSocketListenerFailure(
        message: String,
        stage: String,
        path: String,
        errnoCode: Int32?
    ) -> Bool {
        let key = "\(message)|\(stage)|\(path)|\(errnoCode.map(String.init) ?? "none")"
        let now = Date()
        socketListenerFailureCaptureLock.lock()
        defer { socketListenerFailureCaptureLock.unlock() }
        if let lastCapturedAt = socketListenerFailureLastCapturedAt[key],
           now.timeIntervalSince(lastCapturedAt) < socketListenerFailureCaptureCooldown {
            return false
        }
        socketListenerFailureLastCapturedAt[key] = now
        return true
    }

    nonisolated static func acceptErrorClassification(errnoCode: Int32) -> String {
        switch errnoCode {
        case EINTR, ECONNABORTED, EAGAIN, EWOULDBLOCK:
            return "immediate_retry"
        case EMFILE, ENFILE, ENOBUFS, ENOMEM:
            return "resource_pressure"
        case EBADF, EINVAL, ENOTSOCK:
            return "fatal"
        default:
            return "retry_with_backoff"
        }
    }

    nonisolated static func shouldRearmListenerForAcceptError(errnoCode: Int32) -> Bool {
        acceptErrorClassification(errnoCode: errnoCode) == "fatal"
    }

    nonisolated static func shouldRetryAcceptImmediately(errnoCode: Int32) -> Bool {
        acceptErrorClassification(errnoCode: errnoCode) == "immediate_retry"
    }

    nonisolated static func shouldRearmForConsecutiveAcceptFailures(consecutiveFailures: Int) -> Bool {
        consecutiveFailures >= acceptFailureRearmThreshold
    }

    nonisolated static func acceptFailureBackoffMilliseconds(consecutiveFailures: Int) -> Int {
        guard consecutiveFailures > 0 else { return 0 }
        var delay = acceptFailureBaseBackoffMs
        var remaining = consecutiveFailures - 1
        while remaining > 0 {
            if delay >= acceptFailureMaxBackoffMs {
                return acceptFailureMaxBackoffMs
            }
            delay = min(delay * 2, acceptFailureMaxBackoffMs)
            remaining -= 1
        }
        return delay
    }

    nonisolated static func acceptFailureRearmDelayMilliseconds(consecutiveFailures: Int) -> Int {
        max(
            acceptFailureBackoffMilliseconds(consecutiveFailures: consecutiveFailures),
            acceptFailureMinimumRearmDelayMs
        )
    }

    nonisolated static func acceptFailureRecoveryAction(
        errnoCode: Int32,
        consecutiveFailures: Int
    ) -> AcceptFailureRecoveryAction {
        let classification = acceptErrorClassification(errnoCode: errnoCode)
        if classification == "immediate_retry" {
            return .retryImmediately
        }

        if classification == "fatal"
            || shouldRearmForConsecutiveAcceptFailures(consecutiveFailures: consecutiveFailures) {
            return .rearmAfterDelay(
                delayMs: acceptFailureRearmDelayMilliseconds(
                    consecutiveFailures: consecutiveFailures
                )
            )
        }

        return .resumeAfterDelay(
            delayMs: acceptFailureBackoffMilliseconds(
                consecutiveFailures: consecutiveFailures
            )
        )
    }

    nonisolated static func shouldEmitAcceptFailureBreadcrumb(consecutiveFailures: Int) -> Bool {
        guard consecutiveFailures > 0 else { return false }
        if consecutiveFailures <= 3 {
            return true
        }
        return (consecutiveFailures & (consecutiveFailures - 1)) == 0
    }

    nonisolated static func shouldUnlinkSocketPathAfterAcceptLoopCleanup(
        pathMatches: Bool,
        isRunning: Bool,
        activeGeneration: UInt64,
        listenerStartInProgress: Bool
    ) -> Bool {
        guard pathMatches else { return false }
        guard !listenerStartInProgress else { return false }
        return !isRunning && activeGeneration == 0
    }

    private nonisolated static func unixSocketAddress(path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)

        let maxLength = unixSocketPathMaxLength + 1
        var didFit = false
        path.withCString { source in
            let sourceLength = strlen(source)
            guard sourceLength < maxLength else { return }

            _ = withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
                buffer.initializeMemory(as: UInt8.self, repeating: 0)
            }
            withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
                let destination = UnsafeMutableRawPointer(pathPtr).assumingMemoryBound(to: CChar.self)
                strncpy(destination, source, maxLength - 1)
            }
            didFit = true
        }
        return didFit ? addr : nil
    }

    private nonisolated static func bindUnixSocket(_ socket: Int32, path: String) -> Int32? {
        guard var addr = unixSocketAddress(path: path) else { return nil }
        return withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                bind(socket, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    private nonisolated static func makeSocketTimeout(_ timeout: TimeInterval) -> timeval {
        let normalizedTimeout = max(timeout, 0)
        let seconds = floor(normalizedTimeout)
        let microseconds = (normalizedTimeout - seconds) * 1_000_000
        return timeval(tv_sec: Int(seconds), tv_usec: Int32(microseconds.rounded()))
    }

    private nonisolated static func configureSocketTimeouts(_ fd: Int32, timeout: TimeInterval) {
        var socketTimeout = makeSocketTimeout(timeout)
        _ = withUnsafePointer(to: &socketTimeout) { ptr in
            setsockopt(
                fd,
                SOL_SOCKET,
                SO_RCVTIMEO,
                ptr,
                socklen_t(MemoryLayout<timeval>.size)
            )
        }
        _ = withUnsafePointer(to: &socketTimeout) { ptr in
            setsockopt(
                fd,
                SOL_SOCKET,
                SO_SNDTIMEO,
                ptr,
                socklen_t(MemoryLayout<timeval>.size)
            )
        }
    }

    /// True when `path` is a unix socket with a process *currently accepting*
    /// connections on it. A successful connect proves a live acceptor;
    /// ECONNREFUSED / ENOENT prove a stale or absent socket we may safely replace.
    /// This is the C11-155 guard that prevents a build from unlinking a live
    /// peer's socket at bind time.
    nonisolated static func socketHasLiveListener(path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0,
              (st.st_mode & mode_t(S_IFMT)) == mode_t(S_IFSOCK) else {
            return false
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        configureSocketTimeouts(fd, timeout: 0.25)
        guard var addr = unixSocketAddress(path: path) else { return false }
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return result == 0
    }

    /// Keeps the shared `/tmp` name a pre-C11H-364 build bound for this
    /// channel pointing at the new listener, so a terminal stamped with that
    /// name before an update still reaches c11. Only a missing name, our own
    /// link or our own dead socket is replaced; the alias is never removed on
    /// stop, so no other account can take the name while c11 is down.
    static func installLegacySocketAlias(boundPath: String) {
        guard let legacyPath = SocketControlSettings.legacyAliasPath(forBoundPath: boundPath) else { return }
        let outcome = C11UserRuntime.installLegacyAlias(
            at: legacyPath,
            target: boundPath,
            hasLiveListener: { socketHasLiveListener(path: $0) }
        )
        guard outcome != .installed else { return }
        let detail: String
        switch outcome {
        case .keptForeign(let owner): detail = "owner_uid=\(owner)"
        case .keptLivePeer: detail = "live_peer"
        case .keptOther: detail = "not_a_socket"
        case .failed(let code): detail = "errno=\(code)"
        case .installed: detail = "installed"
        }
        print("TerminalController: socket.legacy_alias.refused path=\(legacyPath) \(detail)")
        sentryBreadcrumb(
            "socket.legacy_alias.refused",
            category: "socket",
            data: ["path": legacyPath, "detail": detail]
        )
    }

    /// A unique, build-local socket path to bind when the requested path is held
    /// by a live peer (C11-155). The shared prod default falls back to the
    /// user-scoped stable path; any other path gets a pid-stamped sibling so it
    /// is guaranteed not to collide.
    nonisolated static func safeAlternateSocketPath(
        afterPeerAliveAt requestedPath: String,
        currentUserID: uid_t = getuid(),
        processIdentifier: pid_t = getpid()
    ) -> String {
        if requestedPath == SocketControlSettings.stableDefaultSocketPath {
            return SocketControlSettings.userScopedStableSocketPath(currentUserID: currentUserID)
        }
        let url = URL(fileURLWithPath: requestedPath)
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        let directory = url.deletingLastPathComponent()
        let fileName = ext.isEmpty
            ? "\(base)-\(processIdentifier)"
            : "\(base)-\(processIdentifier).\(ext)"
        return directory.appendingPathComponent(fileName, isDirectory: false).path
    }

    private nonisolated static func bindListenerSocket(_ socket: Int32, path: String) -> SocketBindAttemptResult {
        if let errnoCode = ensureSocketParentDirectoryExists(path: path) {
            return .failure(path: path, stage: "create_directory", errnoCode: errnoCode)
        }
        // C11-155: never unlink a socket a live peer is still serving — that is
        // the bind-time stomp that wedges the peer. Probe liveness before unlink.
        if socketHasLiveListener(path: path) {
            return .peerAlive(path: path)
        }
        if unlink(path) != 0, errno != ENOENT {
            return .failure(path: path, stage: "unlink", errnoCode: errno)
        }

        guard let bindResult = bindUnixSocket(socket, path: path) else {
            return .pathTooLong(path: path)
        }
        guard bindResult >= 0 else {
            return .failure(path: path, stage: "bind", errnoCode: errno)
        }
        return .success(path: path)
    }

    private nonisolated static func ensureSocketParentDirectoryExists(path: String) -> Int32? {
        let parentURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        // c11's per-user folder must be 0700 and ours before anything binds in
        // it; a symlink or a folder another account owns is refused (C11H-364).
        if C11UserRuntime.isInsideDirectory(path) {
            do {
                try C11UserRuntime.ensureDirectory()
                return nil
            } catch let error as POSIXError {
                return error.code.rawValue
            } catch {
                return EACCES
            }
        }
        do {
            try FileManager.default.createDirectory(
                at: parentURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            return nil
        } catch let error as NSError {
            if error.domain == NSPOSIXErrorDomain {
                return Int32(error.code)
            }
            return EIO
        }
    }

    nonisolated static func fallbackSocketPathAfterBindFailure(
        requestedPath: String,
        stage: String,
        errnoCode: Int32,
        currentUserID: uid_t = getuid()
    ) -> String? {
        guard requestedPath == SocketControlSettings.stableDefaultSocketPath else {
            return nil
        }

        switch stage {
        case "unlink" where errnoCode == EACCES || errnoCode == EPERM:
            return SocketControlSettings.userScopedStableSocketPath(currentUserID: currentUserID)
        case "bind" where errnoCode == EACCES || errnoCode == EPERM || errnoCode == EADDRINUSE:
            return SocketControlSettings.userScopedStableSocketPath(currentUserID: currentUserID)
        default:
            return nil
        }
    }

    func start(workspaceManager: WorkspaceManager, socketPath: String, accessMode: SocketControlMode) {
        _ = AppNapActivityCoordinator.shared
        self.workspaceManager = workspaceManager
        self.accessMode = accessMode

        let existing = withListenerState {
            (isRunning: isRunning, socketPath: self.socketPath, acceptLoopAlive: acceptLoopAlive)
        }

        if existing.isRunning && existing.socketPath == socketPath && existing.acceptLoopAlive {
            self.accessMode = accessMode
            applySocketPermissions()
            return
        }

        if existing.isRunning {
            stop()
        }

        var activeSocketPath = socketPath
        withListenerState {
            self.socketPath = activeSocketPath
            listenerStartInProgress = true
        }
        var listenerActivated = false
        defer {
            if !listenerActivated {
                withListenerState {
                    listenerStartInProgress = false
                }
            }
        }

        // Create socket
        let newServerSocket = socket(AF_UNIX, SOCK_STREAM, 0)
        guard newServerSocket >= 0 else {
            let errnoCode = errno
            print("TerminalController: Failed to create socket")
            reportSocketListenerFailure(
                message: "socket.listener.start.failed",
                stage: "create_socket",
                errnoCode: errnoCode
            )
            return
        }

        var bindAttempt = Self.bindListenerSocket(newServerSocket, path: activeSocketPath)
        // C11-155: the requested path is held by a live peer. Rebind on a safe,
        // build-local alternate rather than wedge the incumbent.
        if case .peerAlive(let occupiedPath) = bindAttempt {
            let fallbackPath = Self.safeAlternateSocketPath(afterPeerAliveAt: occupiedPath)
            sentryBreadcrumb(
                "socket.listener.peerAlive.fallback",
                category: "socket",
                data: [
                    "occupiedPath": occupiedPath,
                    "fallbackPath": fallbackPath
                ]
            )
            if fallbackPath != occupiedPath {
                activeSocketPath = fallbackPath
                withListenerState {
                    self.socketPath = activeSocketPath
                }
                bindAttempt = Self.bindListenerSocket(newServerSocket, path: activeSocketPath)
            }
        }
        if case .failure(let failedPath, let failedStage, let failedErrnoCode) = bindAttempt,
           let fallbackPath = Self.fallbackSocketPathAfterBindFailure(
               requestedPath: failedPath,
               stage: failedStage,
               errnoCode: failedErrnoCode
           ),
           fallbackPath != failedPath {
            sentryBreadcrumb(
                "socket.listener.path.fallback",
                category: "socket",
                data: [
                    "requestedPath": failedPath,
                    "fallbackPath": fallbackPath,
                    "stage": failedStage,
                    "errno": Int(failedErrnoCode)
                ]
            )
            activeSocketPath = fallbackPath
            withListenerState {
                self.socketPath = activeSocketPath
            }
            bindAttempt = Self.bindListenerSocket(newServerSocket, path: activeSocketPath)
        }

        switch bindAttempt {
        case .success(let boundPath):
            activeSocketPath = boundPath
            withListenerState {
                self.socketPath = activeSocketPath
            }
        case .pathTooLong(let failedPath):
            close(newServerSocket)
            reportSocketListenerFailure(
                message: "socket.listener.start.failed",
                stage: "bind_path_too_long",
                errnoCode: ENAMETOOLONG,
                extra: [
                    "path": failedPath,
                    "pathLength": failedPath.utf8.count,
                    "maxPathLength": Self.unixSocketPathMaxLength
                ]
            )
            return
        case .failure(let failedPath, let failedStage, let failedErrnoCode):
            print("TerminalController: Failed to bind socket")
            close(newServerSocket)
            reportSocketListenerFailure(
                message: "socket.listener.start.failed",
                stage: failedStage,
                errnoCode: failedErrnoCode,
                extra: ["path": failedPath]
            )
            return
        case .peerAlive(let occupiedPath):
            // Even the safe alternate is held by a live peer (extremely unlikely).
            // Refuse to stomp; report and bail rather than wedge anyone.
            print("TerminalController: Refusing to bind — live peer owns socket")
            close(newServerSocket)
            reportSocketListenerFailure(
                message: "socket.listener.start.failed",
                stage: "peer_alive",
                errnoCode: EADDRINUSE,
                extra: ["path": occupiedPath]
            )
            return
        }

        applySocketPermissions()

        // Listen
        guard listen(newServerSocket, Self.socketListenBacklog) >= 0 else {
            let errnoCode = errno
            print("TerminalController: Failed to listen on socket")
            close(newServerSocket)
            reportSocketListenerFailure(
                message: "socket.listener.start.failed",
                stage: "listen",
                errnoCode: errnoCode
            )
            return
        }

        SocketControlSettings.recordLastSocketPath(activeSocketPath)
        CodexLaunchBoundaryMarkerStore.recordBoundSocketPath(activeSocketPath)
        Self.installLegacySocketAlias(boundPath: activeSocketPath)

        let generation = withListenerState {
            isRunning = true
            pendingAcceptLoopRearmGeneration = nil
            pendingAcceptLoopResumeGeneration = nil
            nextAcceptLoopGeneration &+= 1
            let generation = nextAcceptLoopGeneration
            activeAcceptLoopGeneration = generation
            serverSocket = newServerSocket
            listenerStartInProgress = false
            return generation
        }
        listenerActivated = true
        let listenerSocket = newServerSocket
        print("TerminalController: Listening on \(activeSocketPath)")
        sentryBreadcrumb(
            "socket.listener.listening",
            category: "socket",
            data: [
                "path": activeSocketPath,
                "mode": accessMode.rawValue,
                "generation": generation,
                "backlog": Self.socketListenBacklog
            ]
        )
        NotificationCenter.default.post(
            name: .socketListenerDidStart,
            object: self,
            userInfo: ["path": activeSocketPath]
        )

        // Wire batched port scanner results back to workspace state.
        PortScanner.shared.onPortsUpdated = { [weak self] workspaceId, panelId, ports in
            MainActor.assumeIsolated {
                guard let self, let workspaceManager = self.workspaceManager else { return }
                guard let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else { return }
                let validSurfaceIds = Set(workspace.panels.keys)
                guard validSurfaceIds.contains(panelId) else { return }
                workspace.applyScannedListeningPorts(ports, forPanel: panelId)
            }
        }

        // Accept connections in background thread
        Thread.detachNewThread { [weak self] in
            self?.acceptLoop(listenerSocket: listenerSocket, generation: generation)
        }
    }

    nonisolated func socketListenerHealth(expectedSocketPath: String) -> SocketListenerHealth {
        let snapshot = listenerStateSnapshot()
        let pathMatches = snapshot.socketPath == expectedSocketPath

        var st = stat()
        let exists = lstat(expectedSocketPath, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK

        return SocketListenerHealth(
            isRunning: snapshot.isRunning,
            acceptLoopAlive: snapshot.acceptLoopAlive,
            socketPathMatches: pathMatches,
            socketPathExists: exists
        )
    }

    nonisolated static func probeSocketCommand(
        _ command: String,
        at socketPath: String,
        timeout: TimeInterval
    ) -> String? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        Self.configureSocketTimeouts(fd, timeout: timeout)

#if os(macOS)
        var noSigPipe: Int32 = 1
        _ = withUnsafePointer(to: &noSigPipe) { ptr in
            setsockopt(
                fd,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                ptr,
                socklen_t(MemoryLayout<Int32>.size)
            )
        }
#endif

        var addr = sockaddr_un()
        memset(&addr, 0, MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)

        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= maxLen else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            memset(raw, 0, maxLen)
            for index in 0..<pathBytes.count {
                raw[index] = pathBytes[index]
            }
        }

        let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \.sun_path) ?? 0
        let addrLen = socklen_t(pathOffset + pathBytes.count)
#if os(macOS)
        addr.sun_len = UInt8(min(Int(addrLen), 255))
#endif

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                connect(fd, sockaddrPtr, addrLen)
            }
        }
        guard connectResult == 0 else { return nil }

        let payload = command + "\n"
        let wroteAll = payload.withCString { cString in
            var remaining = strlen(cString)
            var pointer = UnsafeRawPointer(cString)
            while remaining > 0 {
                let written = write(fd, pointer, remaining)
                if written <= 0 { return false }
                remaining -= written
                pointer = pointer.advanced(by: written)
            }
            return true
        }
        guard wroteAll else { return nil }

        var buffer = [UInt8](repeating: 0, count: 4096)
        var response = ""

        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                let readErrno = errno
                if readErrno == EAGAIN || readErrno == EWOULDBLOCK {
                    break
                }
                return nil
            }
            if count == 0 {
                break
            }
            if let chunk = String(bytes: buffer[0..<count], encoding: .utf8) {
                response.append(chunk)
                if let newlineIndex = response.firstIndex(of: "\n") {
                    return String(response[..<newlineIndex])
                }
            }
        }

        let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated func stop() {
        let (socketToClose, socketPathToUnlink) = withListenerState {
            isRunning = false
            acceptLoopAlive = false
            pendingAcceptLoopRearmGeneration = nil
            pendingAcceptLoopResumeGeneration = nil
            listenerStartInProgress = false
            nextAcceptLoopGeneration &+= 1
            activeAcceptLoopGeneration = 0
            let socketToClose = serverSocket
            serverSocket = -1
            return (socketToClose, socketPath)
        }
        if socketToClose >= 0 {
            close(socketToClose)
        }
        // Skip the unlink when we never bound a path. Calling unlink on the
        // stable default while a sibling c11 process owns that bind point is
        // the C11-105 production bug — the dentry is removed under the live
        // owner, leaving every `c11 <cmd>` reporting "Socket not found".
        if !socketPathToUnlink.isEmpty {
            unlink(socketPathToUnlink)
        }
    }

    private nonisolated func unlinkSocketPathIfListenerStillInactive(_ path: String) {
        guard !path.isEmpty else { return }
        let shouldUnlink = withListenerState {
            Self.shouldUnlinkSocketPathAfterAcceptLoopCleanup(
                pathMatches: socketPath == path,
                isRunning: isRunning,
                activeGeneration: activeAcceptLoopGeneration,
                listenerStartInProgress: listenerStartInProgress
            )
        }
        if shouldUnlink {
            unlink(path)
        }
    }

    private func applySocketPermissions() {
        let permissions = mode_t(accessMode.socketFilePermissions)
        let currentSocketPath = withListenerState { socketPath }
        if chmod(currentSocketPath, permissions) != 0 {
            let errnoCode = errno
            print(
                "TerminalController: Failed to set socket permissions to \(String(permissions, radix: 8)) for \(currentSocketPath)"
            )
            sentryBreadcrumb(
                "socket.listener.permissions.failed",
                category: "socket",
                data: socketListenerEventData(
                    stage: "chmod",
                    errnoCode: errnoCode,
                    extra: ["permissions": String(permissions, radix: 8)]
                )
            )
        }
    }

    nonisolated static func configureAcceptedClientSocket(_ socket: Int32) -> Bool {
        var noSigPipe: Int32 = 1
        return setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                          socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    /// The caller owns the socket and must end the connection on failure: some
    /// bytes may already have been sent, so another reply would corrupt framing.
    nonisolated static let defaultSocketResponseWriteTimeout: TimeInterval = 5

    nonisolated static func writeSocketResponse(
        _ response: String,
        to socket: Int32,
        timeout: TimeInterval = defaultSocketResponseWriteTimeout
    ) -> Bool {
        let deadline = DispatchTime.now() + timeout
        let payload = Array((response + "\n").utf8)
        // Darwin's sosendcheck tests SS_NBIO for buffer-space waits;
        // MSG_DONTWAIT alone only prevents waiting for the send-buffer lock.
        // This connection thread exclusively owns the descriptor, so temporarily
        // changing its mode cannot race another reader/writer.
        let originalFlags = fcntl(socket, F_GETFL)
        guard originalFlags >= 0,
              fcntl(socket, F_SETFL, originalFlags | O_NONBLOCK) == 0 else { return false }
        let succeeded = payload.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                guard DispatchTime.now() < deadline else { return false }
                // Partial progress never resets the budget.
                let written = send(socket, bytes.baseAddress!.advanced(by: offset),
                                   bytes.count - offset, MSG_DONTWAIT)
                if written > 0 {
                    offset += written
                    continue
                }
                guard written < 0 else { return false }
                let sendError = errno
                if sendError == EINTR { continue }
                guard sendError == EAGAIN || sendError == EWOULDBLOCK else { return false }

                let now = DispatchTime.now()
                guard now < deadline else { return false }
                let remaining = deadline.uptimeNanoseconds - now.uptimeNanoseconds
                let milliseconds = Int32((remaining + 999_999) / 1_000_000)
                var descriptor = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&descriptor, 1, milliseconds)
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0,
                      descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL) == 0 else {
                    return false
                }
            }
            return true
        }
        // Restore blocking reads before serving another command. Failure to
        // restore also ends the connection, even if the entire frame was sent.
        let restored = fcntl(socket, F_SETFL, originalFlags) == 0
        return succeeded && restored
    }

    private func passwordAuthRequiredResponse(for command: String) -> String {
        let message = "Authentication required. Send auth <password> first."
        guard command.hasPrefix("{"),
              let data = command.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] else {
            return "ERROR: Authentication required — send auth <password> first"
        }
        let id = dict["id"]
        return v2Error(id: id, code: "auth_required", message: message)
    }

    private func passwordLoginV1ResponseIfNeeded(for command: String, authenticated: inout Bool) -> String? {
        let lowered = command.lowercased()
        guard lowered == "auth" || lowered.hasPrefix("auth ") else {
            return nil
        }
        guard socketPasswordSource.hasConfiguredPassword else {
            return "ERROR: Password mode is enabled but no socket password is configured in Settings."
        }

        let provided: String
        if lowered == "auth" {
            provided = ""
        } else {
            provided = String(command.dropFirst(5))
        }
        guard !provided.isEmpty else {
            return "ERROR: Missing password. Usage: auth <password>"
        }
        guard socketPasswordSource.verify(provided) else {
            return "ERROR: Invalid password"
        }
        authenticated = true
        return "OK: Authenticated"
    }

    private func passwordLoginV2ResponseIfNeeded(for command: String, authenticated: inout Bool) -> String? {
        guard command.hasPrefix("{"),
              let data = command.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] else {
            return nil
        }
        let id = dict["id"]
        let method = (dict["method"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard method == "auth.login" else {
            return nil
        }

        guard let params = dict["params"] as? [String: Any],
              let provided = params["password"] as? String else {
            return v2Error(id: id, code: "invalid_params", message: "auth.login requires params.password")
        }

        guard socketPasswordSource.hasConfiguredPassword else {
            return v2Error(
                id: id,
                code: "auth_unconfigured",
                message: "Password mode is enabled but no socket password is configured in Settings."
            )
        }

        guard socketPasswordSource.verify(provided) else {
            return v2Error(id: id, code: "auth_failed", message: "Invalid password")
        }
        authenticated = true
        return v2Ok(id: id, result: ["authenticated": true])
    }

    private func authResponseIfNeeded(for command: String, authenticated: inout Bool) -> String? {
        guard accessMode.requiresPasswordAuth else {
            return nil
        }
        if let v2Response = passwordLoginV2ResponseIfNeeded(for: command, authenticated: &authenticated) {
            return v2Response
        }
        if let v1Response = passwordLoginV1ResponseIfNeeded(for: command, authenticated: &authenticated) {
            return v1Response
        }
        if !authenticated {
            return passwordAuthRequiredResponse(for: command)
        }
        return nil
    }

    private nonisolated func acceptLoop(listenerSocket: Int32, generation: UInt64) {
        let armedAcceptLoop = withListenerState {
            guard generation == activeAcceptLoopGeneration else { return false }
            acceptLoopAlive = true
            return true
        }
        guard armedAcceptLoop else {
            return
        }

        sentryBreadcrumb(
            "socket.listener.accept_loop.started",
            category: "socket",
            data: socketListenerEventData(
                stage: "accept_loop_start",
                extra: [
                    "generation": generation,
                    "listenerSocket": Int(listenerSocket)
                ]
            )
        )

        var exitReason = "stopped"
        var lastAcceptErrno: Int32?
        var lastAcceptErrnoClass = "none"
        var rearmRequested = false
        var resumeRequested = false

        defer {
            let cleanup = withListenerState {
                guard generation == activeAcceptLoopGeneration else {
                    return (
                        shouldCaptureExit: false,
                        socketToClose: Int32(-1),
                        pathToUnlink: nil as String?
                    )
                }

                if resumeRequested && exitReason == "accept_backoff_resume" {
                    acceptLoopAlive = false
                    return (
                        shouldCaptureExit: false,
                        socketToClose: Int32(-1),
                        pathToUnlink: nil as String?
                    )
                }

                if isRunning && exitReason == "stopped" {
                    exitReason = "unexpected_loop_exit"
                }
                let shouldCaptureExit = exitReason != "stopped"

                acceptLoopAlive = false
                isRunning = false
                activeAcceptLoopGeneration = 0
                pendingAcceptLoopResumeGeneration = nil

                var socketToClose: Int32 = -1
                var pathToUnlink: String?
                if serverSocket == listenerSocket {
                    socketToClose = serverSocket
                    serverSocket = -1
                    if shouldCaptureExit {
                        pathToUnlink = socketPath
                    }
                }
                return (shouldCaptureExit, socketToClose, pathToUnlink)
            }

            if cleanup.socketToClose >= 0 {
                close(cleanup.socketToClose)
            }
            if let pathToUnlink = cleanup.pathToUnlink {
                unlinkSocketPathIfListenerStillInactive(pathToUnlink)
            }

            if cleanup.shouldCaptureExit {
                let data = socketListenerEventData(
                    stage: "accept_loop_exit",
                    errnoCode: lastAcceptErrno,
                    extra: [
                        "reason": exitReason,
                        "generation": generation,
                        "errnoClass": lastAcceptErrnoClass,
                        "rearmRequested": rearmRequested ? 1 : 0,
                        "resumeRequested": resumeRequested ? 1 : 0
                    ]
                )
                sentryBreadcrumb("socket.listener.accept_loop.exited", category: "socket", data: data)
                sentryCaptureError(
                    "socket.listener.accept_loop.exited",
                    category: "socket",
                    data: data,
                    contextKey: "socket_listener"
                )
            }
        }

        var consecutiveFailures = 0

        while shouldContinueAcceptLoop(generation: generation) {
            var clientAddr = sockaddr_un()
            var clientAddrLen = socklen_t(MemoryLayout<sockaddr_un>.size)

            let clientSocket = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    accept(listenerSocket, sockaddrPtr, &clientAddrLen)
                }
            }

            guard clientSocket >= 0 else {
                if !shouldContinueAcceptLoop(generation: generation) {
                    exitReason = "stopped"
                    break
                }

                let errnoCode = errno
                lastAcceptErrno = errnoCode
                let errnoClass = Self.acceptErrorClassification(errnoCode: errnoCode)
                lastAcceptErrnoClass = errnoClass

                if Self.shouldRetryAcceptImmediately(errnoCode: errnoCode) {
                    continue
                }

                consecutiveFailures += 1
                let recoveryAction = Self.acceptFailureRecoveryAction(
                    errnoCode: errnoCode,
                    consecutiveFailures: consecutiveFailures
                )

                if Self.shouldEmitAcceptFailureBreadcrumb(consecutiveFailures: consecutiveFailures) {
                    sentryBreadcrumb(
                        "socket.listener.accept.failed",
                        category: "socket",
                        data: socketListenerEventData(
                            stage: "accept",
                            errnoCode: errnoCode,
                            extra: [
                                "consecutiveFailures": consecutiveFailures,
                                "generation": generation,
                                "errnoClass": errnoClass,
                                "delayMs": recoveryAction.delayMs,
                                "recoveryAction": recoveryAction.debugLabel
                            ]
                        )
                    )
                }

                let shouldRearmForFatalErrno = Self.shouldRearmListenerForAcceptError(errnoCode: errnoCode)

                if case .rearmAfterDelay(let delayMs) = recoveryAction {
                    exitReason = shouldRearmForFatalErrno
                        ? "fatal_accept_error"
                        : "persistent_accept_failures"
                    rearmRequested = true
                    withListenerState {
                        pendingAcceptLoopRearmGeneration = generation
                    }
                    scheduleListenerRearm(
                        generation: generation,
                        errnoCode: errnoCode,
                        consecutiveFailures: consecutiveFailures,
                        delayMs: delayMs
                    )
                    break
                }

                if case .resumeAfterDelay(let delayMs) = recoveryAction {
                    exitReason = "accept_backoff_resume"
                    resumeRequested = true
                    withListenerState {
                        pendingAcceptLoopResumeGeneration = generation
                    }
                    scheduleAcceptLoopResume(
                        listenerSocket: listenerSocket,
                        generation: generation,
                        errnoCode: errnoCode,
                        consecutiveFailures: consecutiveFailures,
                        delayMs: delayMs
                    )
                    break
                }

                continue
            }

            consecutiveFailures = 0

            // This thread lives as long as the listener, so drain per connection
            // rather than at thread exit (C11-211).
            autoreleasepool {
                // Read the peer here, before the worker starts: this is the
                // earliest look c11 gets, and the only one that can name a peer
                // that closes soon after. It also pins native subscribers, so a
                // later request cannot borrow a reused peer PID.
                guard let peer = Self.prepareAcceptedSocket(
                    clientSocket,
                    c11Only: self.systemCapabilitiesRuntimeSnapshot().accessMode == SocketControlMode.c11Only.rawValue
                ) else {
                    close(clientSocket)
                    return
                }

                // Handle client in new thread
                AppNapActivityCoordinator.shared.socketClientDidConnect()
                Thread.detachNewThread { [weak self] in
                    defer { AppNapActivityCoordinator.shared.socketClientDidDisconnect() }
                    guard let self else {
                        close(clientSocket)
                        return
                    }
                    self.handleClient(clientSocket, peer: peer)
                }
            }
        }
    }

    private nonisolated func scheduleAcceptLoopResume(
        listenerSocket: Int32,
        generation: UInt64,
        errnoCode: Int32,
        consecutiveFailures: Int,
        delayMs: Int
    ) {
        let deadline = DispatchTime.now() + .milliseconds(delayMs)
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            let shouldResume = self.withListenerState {
                guard self.pendingAcceptLoopResumeGeneration == generation else { return false }
                guard self.activeAcceptLoopGeneration == generation else {
                    self.pendingAcceptLoopResumeGeneration = nil
                    return false
                }
                guard self.isRunning, self.serverSocket == listenerSocket else {
                    self.pendingAcceptLoopResumeGeneration = nil
                    return false
                }
                self.pendingAcceptLoopResumeGeneration = nil
                return true
            }
            guard shouldResume else { return }

            sentryBreadcrumb(
                "socket.listener.resume.requested",
                category: "socket",
                data: self.socketListenerEventData(
                    stage: "accept_resume",
                    errnoCode: errnoCode,
                    extra: [
                        "generation": generation,
                        "consecutiveFailures": consecutiveFailures,
                        "resumeDelayMs": delayMs
                    ]
                )
            )

            Thread.detachNewThread { [weak self] in
                self?.acceptLoop(listenerSocket: listenerSocket, generation: generation)
            }
        }
    }

    private nonisolated func scheduleListenerRearm(
        generation: UInt64,
        errnoCode: Int32,
        consecutiveFailures: Int,
        delayMs: Int
    ) {
        let deadline = DispatchTime.now() + .milliseconds(delayMs)
        DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            guard let workspaceManager = self.workspaceManager else { return }
            guard let restartPath = self.withListenerState({ () -> String? in
                guard self.pendingAcceptLoopRearmGeneration == generation else { return nil }
                self.pendingAcceptLoopRearmGeneration = nil
                return self.socketPath
            }) else { return }

            let restartMode = self.accessMode

            sentryBreadcrumb(
                "socket.listener.rearm.requested",
                category: "socket",
                data: self.socketListenerEventData(
                    stage: "accept_rearm",
                    errnoCode: errnoCode,
                    extra: [
                        "generation": generation,
                        "consecutiveFailures": consecutiveFailures,
                        "rearmDelayMs": delayMs
                    ]
                )
            )

            self.stop()
            self.start(workspaceManager: workspaceManager, socketPath: restartPath, accessMode: restartMode)
        }
    }

    private func handleClient(_ socket: Int32, peer: AcceptedPeer) {
        defer { close(socket) }
        serveAcceptedClient(
            socket,
            peer: peer,
            ownership: { HCProcessAdmission.shared.checkOnSocketWorker(peer: $0, requiresOwnership: $1) },
            shouldContinue: { withListenerState { isRunning } },
            execute: { processCommandUsingSocketExecutionPolicy($0) }
        )
    }

    /// One accepted connection under the socket mode's caller rule.
    ///
    /// In `c11Only` every command is judged by who sent it: a process descended
    /// from this app passes, any other must be inside a terminal c11's own hc
    /// core holds (`ownership`), and a caller c11 could not identify at accept
    /// gets no command at all, reads included. It had closed its end, so it
    /// could not have read a reply either. This keeps unrelated tools off the
    /// socket; it is a same-user attribution gate, not a boundary against code
    /// already running as the operator (hc holders outlive this app and are not
    /// its descendants, which is why ancestry alone is not the rule).
    ///
    /// The other modes ask for no ancestry, so an unidentified caller is theirs
    /// to judge (the password login, or nothing). The mode is read per command.
    /// `c11Root` stands in for this process in a test.
    func serveAcceptedClient(
        _ socket: Int32,
        peer accepted: AcceptedPeer,
        c11Root: pid_t? = nil,
        ownership: @escaping (HCProcessIdentity?, Bool) -> HCAdmissionCheck,
        shouldContinue: () -> Bool,
        execute: (String) -> String
    ) {
        let peer = accepted.process.flatMap { process in
            process.startTime.map { HCProcessIdentity(pid: process.pid, startTimeMicroseconds: $0) }
        }
        // Ancestry is an answer about the process seen at accept: after the
        // walk, the pid must still be that process, not one that took its number.
        let directDescendant = peer.map {
            isDescendant($0.pid, of: c11Root) && HCLocalProcess.read($0.pid)?.identity == $0
        } ?? false

        serveClientCommandLines(
            socket: socket,
            callerTTYDevice: socketCallerTTYDevice(peerPid: accepted.pid),
            callerPID: accepted.pid,
            nativePeer: accepted.process,
            admission: {
                let c11Only = self.accessMode == .c11Only
                if c11Only, accepted.pid == nil {
                    return HCAdmissionCheck(decision: .notOwned, inventory: nil, stop: .callerUnidentified)
                }
                return ownership(peer, c11Only && !directDescendant)
            },
            shouldContinue: shouldContinue,
            execute: execute
        )
    }

    /// Serves one accepted connection's commands. `admission` is the caller
    /// rule (`serveAcceptedClient`), asked before every command.
    /// In password mode every command must pass this connection's `auth` /
    /// `auth.login` before `execute` or the markdown watch stream runs, and the
    /// login ends with the connection. The mode is read per command, so switching
    /// to password mode also locks connections that are already open.
    ///
    /// A connection that would not pass those two checks right now may make c11
    /// hold only `bounds.unadmittedBytes` of an unfinished command; past that it
    /// is refused and closed, before the rest is read.
    func serveClientCommandLines(
        socket: Int32,
        callerTTYDevice: UInt32?,
        callerPID: pid_t? = nil,
        nativePeer: MailboxStdinBuffer.AgentProcess? = nil,
        admission: (() -> HCAdmissionCheck)? = nil,
        bounds: SocketReaderBounds = .shipped,
        shouldContinue: () -> Bool,
        execute: (String) -> String
    ) {
        var authenticated = false
        var pendingStreamResponse: String?
        Self.serveCommandLines(
            socket: socket,
            bounds: bounds,
            admissionOfLargeLine: {
                // The same two checks a command gets, with no command to run.
                if self.accessMode.requiresPasswordAuth, !authenticated {
                    return .refuse(self.passwordAuthRequiredResponse(for: ""))
                }
                guard let check = admission?(), check.decision != .admitted else { return .admit }
                // The response is built, and its log line written, only for
                // the answer the connection finally gets.
                let response = { check.rejectionResponse(command: "", pid: callerPID) ?? "" }
                return check.decision == .pending ? .notYet(response) : .refuse(response())
            },
            shouldContinue: shouldContinue,
            respond: { command in
                // A pending subscription has not become a stream. Keep the
                // authenticated line connection alive for its bounded retry.
                if let response = pendingStreamResponse {
                    pendingStreamResponse = nil
                    return response
                }
                if let authResponse = authResponseIfNeeded(for: command, authenticated: &authenticated) {
                    return authResponse
                }
                let checked = admission?()
                if let rejection = checked?.rejectionResponse(command: command, pid: callerPID) { return rejection }
                let connection = SocketCommandContext(method: "connection", allowsFocus: false,
                                                      callerTTYDevice: callerTTYDevice, callerPID: callerPID,
                                                      hcInventory: checked?.inventory,
                                                      verifiedHCTerminal: checked?.verifiedTerminal)
                return SocketCommandContext.withContext(connection) {
                    execute(command)
                }
            },
            stream: { command, streamSocket, shouldContinue in
                guard let request = self.parseV2SocketRequest(command),
                      (request.method == "mailbox.native.subscribe" ||
                       (request.method == "markdown.visible" && request.params["watch"] as? Bool == true)) else { return false }
                if let authResponse = self.authResponseIfNeeded(for: command, authenticated: &authenticated) {
                    _ = Self.writeSocketResponse(authResponse, to: streamSocket)
                    return true
                }
                let checked = admission?()
                if let rejection = checked?.rejectionResponse(command: command, pid: callerPID) {
                    if checked?.decision == .pending {
                        pendingStreamResponse = rejection
                        return false
                    }
                    _ = Self.writeSocketResponse(rejection, to: streamSocket)
                    return true
                }
                if let startupResponse = self.startupNotReadyResponse(for: command) {
                    _ = Self.writeSocketResponse(startupResponse, to: streamSocket)
                    return true
                }
                guard shouldContinue() else { return true }
                if CapabilityFeatures.current.supports(.canonicalRoutingKeys),
                   let rejection = LegacyWireAliases.unsupportedRoutingKey(request.params) {
                    _ = Self.writeSocketResponse(
                        self.v2Error(id: request.id, code: rejection.code, message: rejection.message),
                        to: streamSocket
                    )
                    return true
                }
                if let rejection = self.v2RejectUnresolvableTargetHandles(method: request.method, params: request.params) {
                    _ = Self.writeSocketResponse(
                        self.v2Error(id: request.id, code: rejection.code, message: rejection.message),
                        to: streamSocket
                    )
                    return true
                }
                if request.method == "mailbox.native.subscribe" {
                    self.v2StreamNativeMailbox(id: request.id, params: request.params, socket: streamSocket,
                                               peer: nativePeer, shouldContinue: shouldContinue)
                    return true
                }
                let context = SocketCommandContext(
                    method: request.method,
                    allowsFocus: false,
                    callerPanelId: nil,
                    callerTTYDevice: callerTTYDevice,
                    callerPID: callerPID,
                    hcInventory: checked?.inventory,
                    verifiedHCTerminal: checked?.verifiedTerminal
                )
                SocketCommandContext.withContext(context) {
                    self.withSocketCommandPolicy(commandKey: request.method, isV2: true) {
                        self.v2StreamMarkdownVisible(
                            id: request.id,
                            params: request.params,
                            socket: streamSocket,
                            shouldContinue: shouldContinue
                        )
                    }
                }
                return true
            }
        )
    }

    private nonisolated func socketCallerTTYDevice(peerPid: pid_t?) -> UInt32? {
        guard let peerPid else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(peerPid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.e_tdev != UInt32.max else { return nil }
        return info.e_tdev
    }

    /// Attribution is resolved only for a switch attempt, already on main.
    /// Telemetry connections do not incur a new synchronous main hop.
    static func socketCallerPanelId(_ context: SocketCommandContext) -> UUID? {
        if let device = context.callerTTYDevice, let app = AppDelegate.shared {
            for summary in app.listMainWindowSummaries() {
                guard let manager = app.workspaceManagerFor(windowId: summary.windowId) else { continue }
                for workspace in manager.workspaces {
                    for (panelId, tty) in workspace.panelTTYNames {
                        if let panelDevice = TerminalPIDResolver.ttyDevice(for: tty),
                           UInt32(bitPattern: panelDevice) == device { return panelId }
                    }
                }
            }
        }
        return context.callerPanelId
    }

    /// Serves one client connection: reads newline-framed commands until EOF, a read
    /// error, or `shouldContinue()` returns false, and writes back `respond`'s answer
    /// to each non-empty, trimmed command.
    ///
    /// Runs on the connection's own thread, whose root autorelease pool only drains
    /// when the thread exits, i.e. when the client disconnects. A client can hold one
    /// connection open for days (a deck polling `surface.read_text` every few
    /// seconds), so each read drains its own pool; otherwise every command's JSON
    /// parse and encode buffers stay alive until disconnect (C11-211).
    nonisolated static func serveCommandLines(
        socket: Int32,
        bounds: SocketReaderBounds = .shipped,
        shouldContinue: () -> Bool,
        respond: (String) -> String
    ) {
        serveCommandLinesImpl(socket: socket, bounds: bounds, admissionOfLargeLine: nil,
                              shouldContinue: shouldContinue, stream: nil, respond: respond)
    }

    nonisolated static func serveCommandLines(
        socket: Int32,
        bounds: SocketReaderBounds = .shipped,
        admissionOfLargeLine: (() -> LargeLineAdmission)? = nil,
        shouldContinue: () -> Bool,
        respond: (String) -> String,
        stream: @escaping (String, Int32, () -> Bool) -> Bool
    ) {
        serveCommandLinesImpl(socket: socket, bounds: bounds, admissionOfLargeLine: admissionOfLargeLine,
                              shouldContinue: shouldContinue, stream: stream, respond: respond)
    }

    /// How much of one unfinished command a connection may make c11 hold.
    /// Nothing here limits a reply, or how many commands a connection sends.
    struct SocketReaderBounds: Equatable {
        /// The longest command line c11 reads. A longer one is refused and the
        /// connection closed; the line is never run in part.
        var lineBytes: Int
        /// What a connection may buffer of one line before c11 asks whether it
        /// would be admitted right now (the `c11Only` caller rule, the password
        /// login). One that would not is refused and closed at this size.
        var unadmittedBytes: Int
        /// How long a connection at `unadmittedBytes` is held, unread, while
        /// its answer is "not yet" (the terminal inventory is still loading).
        var pendingWait: TimeInterval = 2

        /// Both are checked after each 4 KiB read, so c11 holds up to one read
        /// more. The largest commands c11's own clients send, each as one
        /// line, are a JSON workspace blueprint (the CLI and the app both stop
        /// at 16 MiB, and its `/` characters double when escaped) and one
        /// terminal input (1 MiB, also escaped); 64 MiB is above both. The
        /// login and every command a caller sends before it is admitted are a
        /// few hundred bytes. `pendingWait` is as long as the CLI retries a
        /// "not yet" on a short command.
        static let shipped = SocketReaderBounds(lineBytes: 64 << 20, unadmittedBytes: 1 << 20)
    }

    /// The answer to "would this connection be admitted right now?" for a line
    /// that has reached `unadmittedBytes`. `notYet` carries the reply to send
    /// if the answer has not changed when the wait ends.
    enum LargeLineAdmission {
        case admit
        case notYet(() -> String)
        case refuse(String)
    }

    private nonisolated static let readerLogger = Logger(subsystem: "com.stage11.c11", category: "socket.reader")

    private nonisolated static func serveCommandLinesImpl(
        socket: Int32,
        bounds: SocketReaderBounds,
        admissionOfLargeLine: (() -> LargeLineAdmission)?,
        shouldContinue: () -> Bool,
        stream: ((String, Int32, () -> Bool) -> Bool)?,
        respond: (String) -> String
    ) {
        var buffer = [UInt8](repeating: 0, count: 4096)
        var pending = Data()
        // Bytes at the front of `pending` already known to hold no newline, so
        // a long line is searched once, not once per read.
        var searched = 0
        // Whether the unfinished line in `pending` has passed the admission
        // question at `unadmittedBytes`.
        var lineAdmitted = false

        while shouldContinue() {
            let keepReading: Bool = autoreleasepool {
                let bytesRead = read(socket, &buffer, buffer.count - 1)
                guard bytesRead > 0 else { return false }

                // A read may end inside a UTF-8 character. Decode only after
                // the complete newline-framed request has arrived.
                pending.append(contentsOf: buffer[0..<bytesRead])

                while let newlineIndex = pending[searched...].firstIndex(of: 0x0A) {
                    let line = String(data: pending[..<newlineIndex], encoding: .utf8)
                    pending.removeSubrange(...newlineIndex)
                    searched = 0
                    lineAdmitted = false
                    guard let line else { continue }
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }

                    if stream?(trimmed, socket, shouldContinue) == true { return false }
                    guard writeSocketResponse(respond(trimmed), to: socket) else { return false }
                }
                searched = pending.count

                // Only an unfinished line is left. Bound it before reading on.
                if pending.count > bounds.unadmittedBytes, !lineAdmitted {
                    // "Not yet" is not a refusal: a c11 terminal gets it while
                    // the inventory loads. Nothing more is read meanwhile, so
                    // the sender waits and c11 holds no more of its line.
                    var answer = admissionOfLargeLine?() ?? .admit
                    let waitUntil = ProcessInfo.processInfo.systemUptime + bounds.pendingWait
                    while case .notYet = answer, shouldContinue(), ProcessInfo.processInfo.systemUptime < waitUntil {
                        Thread.sleep(forTimeInterval: 0.025)
                        answer = admissionOfLargeLine?() ?? .admit
                    }
                    let refusal: String?
                    switch answer {
                    case .admit: refusal = nil
                    case .notYet(let response): refusal = response()
                    case .refuse(let response): refusal = response
                    }
                    if let refusal {
                        // No command text enters this log.
                        readerLogger.notice("reader refused unadmitted connection: held=\(pending.count) limit=\(bounds.unadmittedBytes)")
                        _ = writeSocketResponse(refusal, to: socket)
                        return false
                    }
                    lineAdmitted = true
                }
                if pending.count > bounds.lineBytes {
                    readerLogger.notice("reader refused line: held=\(pending.count) limit=\(bounds.lineBytes)")
                    _ = writeSocketResponse(requestTooLargeResponse(limit: bounds.lineBytes), to: socket)
                    return false
                }
                return true
            }
            guard keepReading else { break }
        }
    }

    nonisolated static func requestTooLargeResponse(limit: Int) -> String {
        let message = String(localized: "socket.reader.requestTooLarge",
                             defaultValue: "Request line is longer than c11 reads (\(limit) bytes). The connection is closed.")
        return "ERROR: request_too_large: \(message)"
    }

    // MARK: - Socket command execution policy
    //
    // C11-26: Some v2 methods must run on the socket worker thread, not the main actor,
    // so callers that internally wait on `@MainActor` notifications (e.g. via
    // `v2AwaitCallback` / `waitForTerminalSurface`) cannot deadlock on a nested
    // `CFRunLoopRun` reached from inside an outer `DispatchQueue.main.sync` block.
    // Entries in `socketWorkerV2Methods` are dispatched directly on the worker via
    // `socketWorkerV2Response` and short-hop to `@MainActor` only for bounded slices
    // of work that genuinely need it.
    //
    // Methods absent from `socketWorkerV2Methods` flow through the default-policy
    // path below, which hops to the main thread *before* invoking `processCommand`.
    // That hop is a behavior change vs. pre-C11-26 (where `handleClient` called
    // `processCommand(trimmed)` directly from the worker), and any handler that
    // internally calls `DispatchQueue.main.sync` would self-deadlock on the main
    // queue — libdispatch's `__DISPATCH_WAIT_FOR_QUEUE__` traps with EXC_BREAKPOINT.
    // Handlers reached through this path must use `v2MainSync` (which short-circuits
    // when already on main) instead of bare `DispatchQueue.main.sync`.

    enum SocketCommandExecutionPolicy: Equatable {
        case mainActor
        case socketWorker
    }

    // C11-159: widened private->internal (see DX-5 widening inventory).
    struct V2SocketRequest {
        let id: Any?
        let method: String
        let params: [String: Any]
        /// Retained for the compatibility cases whose old spelling carried
        /// semantics that the canonical method did not (legacy ownerless suppress).
        var rawMethod: String? = nil
        /// C11-337: set when the request used an old method spelling; the
        /// response's generic `ref` values are echoed in that spelling.
        var legacyRefPrefix: String? = nil
    }

    nonisolated static let socketWorkerV2Methods: Set<String> = [
        "agent.event.append",
        // C11H-228: the file check and the load wait run here; the viewer's
        // panel work is one bounded async hop to main.
        "show.open",
        "show.close",
        // Static build facts plus a listener-lock snapshot; no AppKit or
        // workspace state is read by system.capabilities.
        "system.capabilities",
        // Lock-guarded hc diagnostics read. No AppKit and no main hop.
        "hc.diagnostics",
        // `c11 hc ls|get|server|run`: waits on the managed session on this
        // connection's own worker (bounded, 34 s) and reads no AppKit state.
        "hc.call",
        "system.fleet",
        "workspace.set_metadata",
        "workspace.get_metadata",
        "workspace.clear_metadata",
        // Cache telemetry: validated and folded into a lock-guarded store on
        // the worker; the liveness sweep reads it, so no main-thread hop.
        "agent.prompt_cache.report",
        // C11H-320: a hook's account, final message and failure, folded into
        // a lock-guarded store the fleet worker reads; no main-thread hop.
        "agent.report",
        "mailbox.native.subscribe",
        "agents.list",
        "journal.clear",
        "journal.status",
        // Feed list and display notes parse off main and do not move focus.
        "feed.list",
        "feed.note_display",
        "feed.answer",
        // Folder syntax is parsed off-main; live collection validation/commit is one short main hop.
        "workspace.reorder_batch",
        "workspace.group.list",
        "workspace.group.create",
        "workspace.group.rename",
        "workspace.group.delete",
        "workspace.group.ungroup",
        "workspace.group.add",
        "workspace.group.remove",
        "workspace.group.move",
        "workspace.group.collapse",
        "workspace.group.expand",
        "workspace.group.pin",
        "workspace.group.unpin",
        "workspace.group.set_color",
        "workspace.group.set_icon",
        "workspace.group.focus",
        // C11H-299: the group's JSON object, validated on the worker like the
        // workspace object; one bounded async main hop resolves the group.
        "workspace.group.set_metadata",
        "workspace.group.get_metadata",
        "workspace.group.clear_metadata",
        "history.list",
        // Resize dimensions are validated on the worker; live window resolution
        // and the bounded AppKit frame operation share one main-actor hop.
        "window.resize",
        // C11-530: one read-only AppKit copy; JSON encoding stays on the worker.
        "debug.portal.snapshot",
        // C11-468: store read and transcript stats off-main; one main hop
        // decides and schedules the typing.
        "conversation.resume",
        // C11H-196: restore records; one bounded main hop reads or schedules.
        "restore.status",
        "restore.run",
        // Conversation claims and route writes can wait briefly on the actor
        // store; keep that bounded wait off main and hop only for legacy
        // target-handle resolution. Literal panel UUIDs need no AppKit lookup.
        "conversation.claim",
        "conversation.push",
        "panel.send_text",
        "panel.send_key",
        "panel.read_text",
        "panel.read_selection",
        "panel.input_state",
        "panel.retry_input",
        // C11-499: a lock-guarded panel location lookup the CLI makes per command.
        "panel.locate",
        "panel.clear_history",
        // C11H-24: waits (bounded) for hc to confirm an explicit end.
        "panel.end_status",
        // Launch planning reads project config and probes git; keep those
        // bounded I/O operations off-main, then hop to main only for model/UI
        // snapshots and the final surface creation.
        "agent.launch",
        // Pathfinder: a lock-guarded read of the launch watch's verdict.
        "agent.launch_status",
        "config.launch",
        // C11H-199: deck and folder I/O, then agent.launch, which hops to main only for creation.
        "chaos.draw",
        "chaos.cast",
        // C11-165 COR-3: these block their caller on a semaphore waiting for a
        // user click / async submission; on the default (main-actor) policy
        // that wait freezes the app. Run them off-main; each hops to main only
        // for bounded slices via `Task { @MainActor }`.
        "area.confirm",
        "feedback.submit",
        // C11-180: `config.*` reads + mutations are pure state-root file I/O with
        // no AppKit touch → off-main per the socket threading policy. `config.launch`
        // also starts here because it delegates to agent.launch, whose config/git
        // planning stays off-main before a bounded main-thread creation commit.
        "config.list",
        "config.recent",
        "config.stats",
        "config.save",
        "config.edit",
        "config.rm",
        "config.reorder",
        "config.default",
        "flag.raise",
        "flag.lower",
        "flag.list",
        "flag.delegate",
        "flag.undelegate",
        "flag.kind.list",
        "flag.kind.set",
        "flag.kind.rm",
        // C11H-246: the notification dial; its set hops to main only for
        // the defaults write.
        "notification.level.get",
        "notification.level.set",
        // C11H-319: the sound channels; the set hops to main only for the
        // defaults write.
        "notification.sound.get",
        "notification.sound.set",
        // C11H-246: Debug-only read of Notification Center (an XPC round trip).
        "debug.notification.delivered",
        // C11H-126: the machine roster is a defaults store; no main hop.
        "machine.list",
        "machine.set",
        "machine.rm",
        "machine.unlink",
        // C11H-391: starts the links session's core (a bounded async hop).
        "machine.link_session",
        // C11-217: WebKit waits are worker-owned. Their WebKit invocations hop
        // back to main for the short call, but the socket worker owns the
        // potentially long completion wait.
        "browser.eval",
        "browser.wait",
        "browser.download.wait",
        // Markdown WebKit commands query state off-main and use only bounded
        // main-actor hops for panel/model access and JavaScript submission.
        "markdown.scroll",
        "markdown.navigate",
        "markdown.history",
        "markdown.links",
        "markdown.backlinks",
        "markdown.visible",
        "markdown.theme",
        "markdown.typeface",
        "markdown.font",
        "markdown.open_external",
        "browser.profiles.list",
        "browser.profiles.add",
        "browser.profiles.rename",
        "browser.profiles.clear",
        "browser.profiles.delete",
        "browser.cookies.clear",
        // B006: reading/setting cookies and saving storage also await WebKit.
        // Keep those waits and state-file writes off the main actor.
        "browser.cookies.get",
        "browser.cookies.set",
        "browser.state.save",
        "browser.state.load",
        "browser.open_split",
        "browser.navigate",
        "browser.back",
        "browser.forward",
        "browser.reload",
        "browser.snapshot",
        "browser.click",
        "browser.dblclick",
        "browser.hover",
        "browser.focus",
        "browser.type",
        "browser.fill",
        "browser.press",
        "browser.keydown",
        "browser.keyup",
        "browser.check",
        "browser.uncheck",
        "browser.select",
        "browser.scroll",
        "browser.scroll_into_view",
        "browser.screenshot",
        "browser.get.text",
        "browser.get.html",
        "browser.get.value",
        "browser.get.attr",
        "browser.get.count",
        "browser.get.box",
        "browser.get.styles",
        "browser.is.visible",
        "browser.is.enabled",
        "browser.is.checked",
        "browser.find.role",
        "browser.find.text",
        "browser.find.label",
        "browser.find.placeholder",
        "browser.find.alt",
        "browser.find.title",
        "browser.find.testid",
        "browser.find.first",
        "browser.find.last",
        "browser.find.nth",
        "browser.frame.select",
        "browser.dialog.accept",
        "browser.dialog.dismiss",
        "browser.storage.get",
        "browser.storage.set",
        "browser.storage.clear",
        "browser.console.list",
        "browser.console.clear",
        "browser.errors.list",
        "browser.highlight",
        "browser.addinitscript",
        "browser.addscript",
        "browser.addstyle",
    ]

    // C11-4: v1 telemetry commands the worker is allowed to handle off-main.
    // Each entry has a fast-path branch in its handler that runs only when
    // `Self.explicitSocketScope(options:)` returns non-nil — i.e. when the
    // caller passed `--tab=<uuid>` and `--panel=<uuid>` (or `--surface=<uuid>`).
    // For requests without explicit IDs (the slow path that reads "current
    // focused tab"), the worker entry returns nil so the dispatcher falls
    // through to its existing main-sync path. The shell integrations (zsh +
    // bash) always include explicit IDs so the prompt-frequency telemetry
    // hits the fast path; only ad-hoc CLI invocations land on the slow path.
    nonisolated static let socketWorkerV1Commands: Set<String> = [
        "clear_notifications",
        "report_pwd",
        "report_shell_state",
        "report_agent_activity",
        "report_git_branch",
        "clear_git_branch",
        "ports_kick",
        "agent_kick",
    ]

    // C11-217: these legacy input commands can wait for a native terminal
    // surface to attach. Their worker variants perform a bounded main-actor
    // resolve, wait off-main, and hop back for the final injection.
    nonisolated static let socketWorkerBlockingV1Commands: Set<String> = [
        "send",
        "send_key",
        "send_surface",
        "send_key_surface",
    ]

    // C11-156: fire-and-forget sidebar/notification telemetry the Claude Code
    // hook integration issues at tool-call frequency. Each `c11 claude-hook`
    // process (one per tool call, per agent) ends up calling these; their
    // handlers return a bare "OK" the caller discards (`_ = try? sendV1Command`)
    // and mutate only sidebar/notification model state. The default policy
    // runs them under `DispatchQueue.main.sync`, so every hook blocks a
    // socket-worker thread on the main queue. Under a multi-agent fleet — or a
    // crash-restore mass-resume — that serialized main-sync backlog starves
    // the run loop and beachballs the app (the 44s stall captured in
    // ~/Library/Logs/c11/hang.log). Unlike `socketWorkerV1Commands` these
    // don't need an off-main parse + explicit selector: we ack "OK" off-main
    // immediately and re-enter the EXISTING handler via `main.async`, so there
    // is zero logic duplication and the CLI never piles up blocked processes
    // while the run loop drains status writes cooperatively.
    nonisolated static let asyncAckV1Commands: Set<String> = [
        "set_status",
        "set_agent_pid",
        "notify_target",
        "notify_turn_end",
        "notify_needs_you",
    ]

    nonisolated static func executionPolicy(forV2Method method: String) -> SocketCommandExecutionPolicy {
        if socketWorkerV2Methods.contains(method) {
            return .socketWorker
        }
        return .mainActor
    }








    // MARK: - Pure parser helpers (off-main safe)
    //
    // These mirror the @MainActor instance methods `tokenizeArgs`,
    // `parseOptions`, and `parseOptionsNoStop` exactly. They are pure string
    // operations; making them static + nonisolated lets the v1 telemetry
    // worker run them off the main thread without touching the existing
    // call sites (which still want the shorter instance-method names).



    // MARK: - V1 telemetry worker variants (nonisolated, fast-path only)
    //
    // Each worker variant handles the explicit-scope fast path of a
    // high-frequency telemetry command. They mirror the corresponding @MainActor
    // handler bit-for-bit *only* on the fast path — when the args do not
    // contain explicit `--tab=<uuid>` and `--panel=<uuid>`, they return nil
    // so the dispatcher falls through to the main-sync path and the @MainActor
    // handler runs unchanged. The behavioral contract for callers (shell
    // integrations etc.) is identical: parse-time errors still come back as
    // "ERROR: ..." synchronously, and the actual UI mutation is enqueued via
    // `DispatchQueue.main.async` exactly as the @MainActor variant does.








    // MARK: - V2 JSON Socket Protocol







    func v2TreeWindowNode(
        summary: AppDelegate.MainWindowSummary,
        index: Int,
        workspaceNodes: [[String: Any]],
        geometry: MainWindowGeometry? = nil,
        captainProjection: WorkspaceCaptainProjection? = nil
    ) -> [String: Any] {
        var node: [String: Any] = [
            "id": summary.windowId.uuidString,
            "ref": v2Ref(kind: .window, uuid: summary.windowId),
            "index": index,
            "key": summary.isKeyWindow,
            "visible": summary.isVisible,
            "workspace_count": workspaceNodes.count,
            "selected_workspace_id": v2OrNull(summary.selectedWorkspaceId?.uuidString),
            "selected_workspace_ref": v2Ref(kind: .workspace, uuid: summary.selectedWorkspaceId),
            "workspace_groups": AppDelegate.shared?.workspaceManagerFor(windowId: summary.windowId).map {
                v2WorkspaceGroupRecords($0, captainProjection: captainProjection)
            } ?? [],
            // C11H-342: the sidebar's root items in draw order.
            "root_order": AppDelegate.shared?.workspaceManagerFor(windowId: summary.windowId).map {
                v2WorkspaceRootOrder($0)
            } ?? [],
            "workspaces": workspaceNodes
        ]
        // c11 (C11H-197): name, theme, display and frame.
        if let geometry {
            node.merge(WindowGeometryPayload.window(geometry)) { current, _ in current }
        }
        return node
    }

    /// c11 (C11H-197): the window and display block `identify` adds for a window.
    func v2IdentifyWindowGeometry(_ windowId: UUID?) -> [String: Any] {
        guard let windowId, let geometry = AppDelegate.shared?.mainWindowGeometry(windowId: windowId) else {
            return ["window_name": NSNull(), "display": NSNull()]
        }
        return ["window_name": geometry.name ?? NSNull(), "display": WindowGeometryPayload.displayRef(geometry.display)]
    }

    func v2TreeWorkspaceNode(
        workspace: Workspace,
        index: Int,
        selected: Bool,
        captainProjection: WorkspaceCaptainProjection? = nil,
        workspaceMetadataSnapshot: WorkspaceMetadataStore.ReadSnapshot? = nil
    ) -> [String: Any] {
        let captainProjection = captainProjection ?? WorkspaceCaptainCoordinator.captureCurrent()
        var paneByPanelId: [UUID: UUID] = [:]
        var indexInPaneByPanelId: [UUID: Int] = [:]
        var selectedInPaneByPanelId: [UUID: Bool] = [:]

        let paneIds = workspace.bonsplitController.allPaneIds
        for paneId in paneIds {
            let bonsplitTabs = workspace.bonsplitController.tabs(inPane: paneId)
            let selectedBonsplitTab = workspace.bonsplitController.selectedTab(inPane: paneId)
            for (panelIndex, bonsplitTab) in bonsplitTabs.enumerated() {
                guard let panelId = workspace.tabIdFromBonsplitTabId(bonsplitTab.id) else { continue }
                paneByPanelId[panelId] = paneId.id
                indexInPaneByPanelId[panelId] = panelIndex
                selectedInPaneByPanelId[panelId] = (bonsplitTab.id == selectedBonsplitTab?.id)
            }
        }

        var surfacesByPane: [UUID: [[String: Any]]] = [:]
        let focusedSurfaceId = workspace.focusedPanelId
        let relayScope = SocketCommandContext.current?.relayReadScope
        for (surfaceIndex, panel) in orderedPanels(in: workspace).enumerated() {
            let paneUUID = paneByPanelId[panel.id]
            let selectedInPane = selectedInPaneByPanelId[panel.id] ?? false
            var lineage = PanelLineage.shared.node(panelId: panel.id)
            var parentLineage = lineage?.parentPanelId.flatMap { PanelLineage.shared.node(panelId: $0) }
            // C11H-371: a relayed tree names no parent outside this workspace.
            if relayScope != nil, lineage?.parentPanelId != nil, parentLineage?.workspaceId != workspace.id {
                lineage?.parentPanelId = nil
                parentLineage = nil
            }

            var item: [String: Any] = [
                "id": panel.id.uuidString,
                "is_captain": captainProjection.isCaptain(panel.id),
                "ref": v2Ref(kind: .surface, uuid: panel.id),
                "parent_panel_id": v2OrNull(lineage?.parentPanelId?.uuidString),
                "parent_panel_ref": v2Ref(kind: .surface, uuid: lineage?.parentPanelId),
                "parent_panel_title": v2OrNull(parentLineage?.lastTitle),
                "origin": (lineage?.origin ?? .unknown).rawValue,
                "origin_detail": v2OrNull(lineage?.originDetail),
                "created_at": v2OrNull(lineage?.createdAt.map { PanelLineageNode.localTimestamp($0) }),
                "index": surfaceIndex,
                "type": panel.panelType.rawValue,
                "title": workspace.panelTitle(panelId: panel.id) ?? panel.displayTitle,
                "focused": panel.id == focusedSurfaceId,
                "selected": selectedInPane,
                "selected_in_pane": v2OrNull(selectedInPaneByPanelId[panel.id]),
                "pane_id": v2OrNull(paneUUID?.uuidString),
                "pane_ref": v2Ref(kind: .pane, uuid: paneUUID),
                "index_in_pane": v2OrNull(indexInPaneByPanelId[panel.id]),
                "tty": v2OrNull(workspace.panelTTYNames[panel.id])
            ]
            v2SetSeenFields(&item, panelId: panel.id)
            v2SetPromptCacheField(&item, panelId: panel.id)
            v2SetLocationFields(&item, workspace: workspace, panel: panel)
            // Read cached runtime observations; tree must not trigger scans or
            // require the panel to be visible to diagnose restart recovery.
            let sample = PanelMetricsSampler.shared.sample(forSurfaceId: panel.id)
            item["cpu_percent"] = v2OrNull(sample?.cpuPct)
            item["rss_mb"] = v2OrNull(sample?.rssMb)
            item["agent_pid"] = v2OrNull(workspace.mailboxAgentPID(surfaceId: panel.id))
            let (metadata, sources) = Self.canonicalMetadataSnapshot(workspaceId: workspace.id, surfaceId: panel.id)
            item["model"] = v2OrNull(AgentModelPrecedence.effective(
                model: metadata[MetadataKey.model] as? String, modelSource: sources[MetadataKey.model],
                modelLabel: metadata[MetadataKey.modelLabel] as? String, labelSource: sources[MetadataKey.modelLabel],
                detected: metadata[AgentModelDetector.MetadataKeys.detected] as? String).model)
            // C11H-278: when the description text last changed (null without one).
            item.merge(Workspace.descriptionAgeFields(
                updatedAt: PanelMetadataStore.shared.descriptionUpdatedAt(workspaceId: workspace.id, surfaceId: panel.id)
            )) { _, new in new }

            if panel.panelType == .browser, let browserPanel = panel as? BrowserPanel {
                item["url"] = browserPanel.currentURL?.absoluteString ?? ""
            } else {
                item["url"] = NSNull()
            }
            if let markdownPanel = panel as? MarkdownPanel {
                item["file_path"] = markdownPanel.filePath
            }
            if let paneUUID {
                surfacesByPane[paneUUID, default: []].append(item)
            }
        }

        for paneUUID in surfacesByPane.keys {
            surfacesByPane[paneUUID]?.sort {
                let lhs = ($0["index_in_pane"] as? Int) ?? ($0["index"] as? Int) ?? Int.max
                let rhs = ($1["index_in_pane"] as? Int) ?? ($1["index"] as? Int) ?? Int.max
                return lhs < rhs
            }
        }

        // M8: derive content area + per-pane layout from bonsplit's snapshot.
        // Percent values are workspace-relative regardless of split nesting depth.
        let snapshot = workspace.bonsplitController.layoutSnapshot()
        let contentSize = snapshot.containerFrame
        let contentWidth = contentSize.width
        let contentHeight = contentSize.height
        let hasLayout = contentWidth > 0 && contentHeight > 0

        var pixelByPaneId: [UUID: (h0: Int, h1: Int, v0: Int, v1: Int)] = [:]
        var percentByPaneId: [UUID: (h0: Double, h1: Double, v0: Double, v1: Double)] = [:]
        if hasLayout {
            for geom in snapshot.panes {
                guard let paneUUID = UUID(uuidString: geom.paneId) else { continue }
                // Subtract the content origin so coordinates are relative to the workspace
                // content area rather than the host window.
                let relX = geom.frame.x - contentSize.x
                let relY = geom.frame.y - contentSize.y
                let h0 = Int((relX).rounded())
                let h1 = Int((relX + geom.frame.width).rounded())
                let v0 = Int((relY).rounded())
                let v1 = Int((relY + geom.frame.height).rounded())
                pixelByPaneId[paneUUID] = (h0, h1, v0, v1)
                percentByPaneId[paneUUID] = (
                    relX / contentWidth,
                    (relX + geom.frame.width) / contentWidth,
                    relY / contentHeight,
                    (relY + geom.frame.height) / contentHeight
                )
            }
        }

        let splitPathByPaneId = m8SplitPathByPaneId(workspace: workspace)

        let focusedPaneId = workspace.bonsplitController.focusedPaneId
        let panes: [[String: Any]] = paneIds.enumerated().map { paneIndex, paneId in
            let bonsplitTabs = workspace.bonsplitController.tabs(inPane: paneId)
            let surfaceUUIDs: [UUID] = bonsplitTabs.compactMap { workspace.tabIdFromBonsplitTabId($0.id) }
            let selectedBonsplitTab = workspace.bonsplitController.selectedTab(inPane: paneId)
            let selectedPanelUUID = selectedBonsplitTab.flatMap { workspace.tabIdFromBonsplitTabId($0.id) }

            // M8 layout sub-object.
            let path = splitPathByPaneId[paneId.id] ?? []
            let layoutObj: [String: Any]
            if hasLayout, let pix = pixelByPaneId[paneId.id], let pct = percentByPaneId[paneId.id] {
                layoutObj = [
                    "percent": [
                        "H": [pct.h0, pct.h1],
                        "V": [pct.v0, pct.v1]
                    ],
                    "pixels": [
                        "H": [pix.h0, pix.h1],
                        "V": [pix.v0, pix.v1]
                    ],
                    "split_path": path
                ]
            } else {
                layoutObj = [
                    "percent": NSNull(),
                    "pixels": NSNull(),
                    "split_path": path
                ]
            }

            return [
                "id": paneId.id.uuidString,
                "ref": v2Ref(kind: .pane, uuid: paneId.id),
                "index": paneIndex,
                "focused": paneId == focusedPaneId,
                "surface_ids": surfaceUUIDs.map { $0.uuidString },
                "surface_refs": surfaceUUIDs.map { v2Ref(kind: .surface, uuid: $0) },
                "selected_surface_id": v2OrNull(selectedPanelUUID?.uuidString),
                "selected_surface_ref": v2Ref(kind: .surface, uuid: selectedPanelUUID),
                "surface_count": surfaceUUIDs.count,
                "panels": surfacesByPane[paneId.id] ?? [],
                "layout": layoutObj
            ]
        }

        let contentArea: Any
        if hasLayout {
            contentArea = [
                "pixels": [
                    "width": Int(contentWidth.rounded()),
                    "height": Int(contentHeight.rounded())
                ]
            ]
        } else {
            contentArea = NSNull()
        }

        let workspaceMetadata = workspaceMetadataSnapshot ?? WorkspaceMetadataStore.shared.readSnapshot()
        var result: [String: Any] = [
            "metadata": workspaceMetadata.metadata[workspace.id] ?? [:],
            "metadata_sources": workspaceMetadata.sources[workspace.id] ?? [:],
            "id": workspace.id.uuidString,
            "ref": v2Ref(kind: .workspace, uuid: workspace.id),
            "index": index,
            "title": workspace.title,
            "selected": selected,
            "pinned": workspace.isPinned,
            "group_id": v2OrNull(workspace.groupId?.uuidString),
            "root_directory": v2OrNull(workspace.rootDirectory),
            "content_area": contentArea,
            "areas": panes
        ]
        let captain = captainProjection.summary(for: workspace.id)
        var captainFields = captain.jsonObject
        // C11H-371: a relayed tree names no Captain holder outside this
        // workspace; the address and whether one is present stay.
        if let relayScope {
            captainFields["captain_panel_ids"] = captain.holders
                .filter { $0.workspaceID == relayScope.workspace }.map(\.panelID.uuidString)
            if captain.holders.contains(where: { $0.workspaceID != relayScope.workspace }) {
                captainFields["captain_title"] = NSNull()
            }
        }
        result.merge(captainFields) { _, derived in derived }
        return result
    }

    /// Walk the workspace's split tree and produce a root-to-leaf path of
    /// `H:left | H:right | V:top | V:bottom` tokens for every pane. The path is
    /// recomputed on every call — it is **not** a stable identifier and changes
    /// whenever the surrounding splits change.
    private func m8SplitPathByPaneId(workspace: Workspace) -> [UUID: [String]] {
        var result: [UUID: [String]] = [:]
        let tree = workspace.bonsplitController.treeSnapshot()
        m8WalkSplitTree(node: tree, path: [], into: &result)
        return result
    }

    private func m8WalkSplitTree(node: ExternalTreeNode, path: [String], into result: inout [UUID: [String]]) {
        switch node {
        case .pane(let paneNode):
            if let uuid = UUID(uuidString: paneNode.id) {
                result[uuid] = path
            }
        case .split(let splitNode):
            let isHorizontal = splitNode.orientation.lowercased() == "horizontal"
            let firstToken = isHorizontal ? "H:left" : "V:top"
            let secondToken = isHorizontal ? "H:right" : "V:bottom"
            m8WalkSplitTree(node: splitNode.first, path: path + [firstToken], into: &result)
            m8WalkSplitTree(node: splitNode.second, path: path + [secondToken], into: &result)
        }
    }

    // MARK: - V2 Helpers (encoding + result plumbing)
    // MARK: - V2 Helpers (encoding + result plumbing)

    nonisolated func v2OrNull(_ value: Any?) -> Any {
        // Avoid relying on `?? NSNull()` inference (Swift toolchains can disagree).
        if let value { return value }
        return NSNull()
    }

    func v2MainSync<T>(_ body: () -> T) -> T {
        if Thread.isMainThread {
            return body()
        }
        let context = SocketCommandContext.current
        return DispatchQueue.main.sync { SocketCommandContext.withContext(context, body) }
    }

    // 8 s is slightly under the CLI 10 s deadline so the server-side error
    // propagates before SO_RCVTIMEO fires on the caller side.
    // Must stay strictly less than SocketClient.configuredDefaultDeadlineSeconds (10 s).
    private static let kTier1MainThreadDeadlineSeconds: TimeInterval = 8.0

    func v2MainSyncWithDeadline<T>(seconds: TimeInterval = kTier1MainThreadDeadlineSeconds, _ body: @escaping () -> T) -> T? {
        if Thread.isMainThread { return body() }
        var result: T?
        // Cancellation flag: written by the calling (socket) thread after a timeout, read by the
        // main-thread closure. Prevents ghost mutations when the main queue drains after the
        // caller has already received a timeout error and the operation has been declared failed.
        // On Darwin, GCD memory ordering makes this safe in practice. C11-4 can harden further
        // if needed (e.g., os_unfair_lock) for strict memory-model correctness.
        var cancelled = false
        let sema = DispatchSemaphore(value: 0)
        let context = SocketCommandContext.current
        DispatchQueue.main.async {
            if !cancelled { result = SocketCommandContext.withContext(context, body) }
            sema.signal()
        }
        if sema.wait(timeout: .now() + seconds) == .success { return result }
        cancelled = true
        return nil
    }

    nonisolated func v2Ok(id: Any?, result: Any) -> String {
        return v2Encode([
            "id": v2OrNull(id),
            "ok": true,
            // C11-345: old key spellings fold onto canonical keys (see LegacyWireAliases).
            "result": LegacyWireAliases.completeResult(result)
        ])
    }

    nonisolated func v2Error(id: Any?, code: String, message: String, data: Any? = nil) -> String {
        var err: [String: Any] = ["code": code, "message": message]
        if let data {
            // C11-345: error payloads carry the same canonical-only keys as results.
            err["data"] = LegacyWireAliases.completeResult(data)
        }
        return v2Encode([
            "id": v2OrNull(id),
            "ok": false,
            "error": err
        ])
    }

    // C11-159: widened private->internal so per-domain handler extensions can
    // return this type (used as the return of ~all v2* handlers). See DX-5 inventory.
    enum V2CallResult: Error {
        case ok(Any)
        case err(code: String, message: String, data: Any?)
    }

    nonisolated func v2Result(id: Any?, _ res: V2CallResult) -> String {
        switch res {
        case .ok(let payload):
            return v2Ok(id: id, result: payload)
        case .err(let code, let message, let data):
            return v2Error(id: id, code: code, message: message, data: data)
        }
    }

    nonisolated func v2Encode(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              var s = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"error\":{\"code\":\"encode_error\",\"message\":\"Failed to encode JSON\"}}"
        }

        // Ensure single-line responses for the line-oriented socket protocol.
        s = s.replacingOccurrences(of: "\n", with: "\\n")
        return s
    }

    func v2EnsureHandleRef(kind: V2HandleKind, uuid: UUID) -> String {
        // C11H-23: panel numbers are durable. They come from the allocation
        // registry (keyed by UUID, loaded before anything mints), so a
        // surviving shell's `C11_PANEL_NUM` still names it after a restart.
        // The registry is the authority; the map below only caches it. Other
        // kinds stay process-local.
        let durablePanelNumber = kind == .surface
            ? panelAllocations.panelNumber(for: uuid)
            : nil
        if let existing = v2RefByUUID[kind]?[uuid],
           durablePanelNumber == nil || v2CachedPanelNumbers[uuid] == durablePanelNumber {
            return existing
        }
        let next = durablePanelNumber ?? v2NextHandleOrdinal[kind] ?? 1
        let ref = "\(kind.rawValue):\(next)"
        var byUUID = v2RefByUUID[kind] ?? [:]
        var byRef = v2UUIDByRef[kind] ?? [:]
        if let stale = byUUID[uuid] {
            byRef.removeValue(forKey: stale)
            // C11-576's guard admits every known ref; a ref this panel no
            // longer holds must fail closed, not fall back to the focused panel.
            v2KnownRefs.remove(stale)
        }
        if let durablePanelNumber { v2CachedPanelNumbers[uuid] = durablePanelNumber }
        byUUID[uuid] = ref
        byRef[ref] = uuid
        v2RefByUUID[kind] = byUUID
        v2UUIDByRef[kind] = byRef
        v2NextHandleOrdinal[kind] = max(v2NextHandleOrdinal[kind] ?? 1, next + 1)
        v2KnownRefs.insert(ref)
        return ref
    }

    /// `panel:N` for each id, exactly as `v2EnsureHandleRef` would return it,
    /// reading the allocation ledger once rather than once per panel (fleet's
    /// main copy mints one per agent row, C11H-320).
    func v2PanelRefs(_ ids: [UUID]) -> [UUID: String] {
        let ledger = panelAllocations.ledger
        let cached = v2RefByUUID[.surface] ?? [:]
        var refs: [UUID: String] = [:]
        refs.reserveCapacity(ids.count)
        for id in ids {
            if let number = ledger.record(for: id)?.number, v2CachedPanelNumbers[id] == number, let existing = cached[id] {
                refs[id] = existing
            } else {
                refs[id] = v2EnsureHandleRef(kind: .surface, uuid: id)
            }
        }
        return refs
    }

    func v2ResolveHandleRef(_ handle: String) -> UUID? {
        for kind in V2HandleKind.allCases {
            if let id = v2UUIDByRef[kind]?[handle] {
                return id
            }
        }
        // C11-248: legacy `surface:N` / `pane:N` prefixes resolve to the same
        // handle as `tab:N` / `area:N` (one shared ordinal per kind).
        let canonical = LegacyWireAliases.canonicalHandle(handle)
        if canonical != handle {
            for kind in V2HandleKind.allCases {
                if let id = v2UUIDByRef[kind]?[canonical] {
                    return id
                }
            }
        }
        // C11H-23: a durable panel number this process has not displayed yet
        // (a restored or recovered panel) still resolves to its UUID.
        let panelPrefix = "\(V2HandleKind.surface.rawValue):"
        if canonical.hasPrefix(panelPrefix),
           let number = Int(canonical.dropFirst(panelPrefix.count)),
           let id = panelAllocations.panelId(forNumber: number) {
            _ = v2EnsureHandleRef(kind: .surface, uuid: id)
            return id
        }
        return nil
    }

    func v2Ref(kind: V2HandleKind, uuid: UUID?) -> Any {
        guard let uuid else { return NSNull() }
        return v2EnsureHandleRef(kind: kind, uuid: uuid)
    }

    func v2PanelRef(uuid: UUID?) -> Any {
        guard let uuid else { return NSNull() }
        return v2EnsureHandleRef(kind: .surface, uuid: uuid)
    }

    /// Cheap tab-ref-only lookup. Mints (or returns) just the `tab:N`
    /// handle for a panel — a dictionary lookup, no pane/window/locate work.
    /// Used by the bonsplit tab context menu's "Copy surface:N" item, which is
    /// built per tab and must stay cheap. `@MainActor` like the ref maps.
    func surfaceRefOnly(forSurfaceUUID surfaceId: UUID) -> String {
        v2EnsureHandleRef(kind: .surface, uuid: surfaceId)
    }

    /// Every short ref minted this process, by kind, for the C11-568 relaunch
    /// record. Sorted, so two snapshots compare equal when nothing changed.
    func relaunchRefSnapshot() -> [String: [RelaunchRecord.RefEntry]] {
        let kinds: [(String, V2HandleKind)] = [
            ("window", .window), ("workspace", .workspace), ("area", .pane), ("panel", .surface),
        ]
        var out: [String: [RelaunchRecord.RefEntry]] = [:]
        for (name, kind) in kinds {
            out[name] = (v2RefByUUID[kind] ?? [:])
                .map { RelaunchRecord.RefEntry(ref: $0.value, id: $0.key.uuidString) }
                .sorted { $0.ref.localizedStandardCompare($1.ref) == .orderedAscending }
        }
        return out
    }

    /// The integer N of a surface's `surface:N` handle, minting the ref if the
    /// surface doesn't have one yet. Called at tab creation so every surface is
    /// numbered the moment it exists (the tab-bar ordinal display and
    /// `C11_SURFACE_NUM` both depend on eager minting).
    func surfaceOrdinal(forSurfaceUUID surfaceId: UUID) -> Int {
        let ref = v2EnsureHandleRef(kind: .surface, uuid: surfaceId)
        return Int(ref.dropFirst("\(V2HandleKind.surface.rawValue):".count)) ?? 0
    }

    /// The integer N of a workspace's `workspace:N` handle, minting the ref if
    /// it doesn't exist yet. The sidebar card shows this number, so it must be
    /// the same one the CLI targets.
    func workspaceOrdinal(forWorkspaceUUID workspaceId: UUID) -> Int {
        let ref = v2EnsureHandleRef(kind: .workspace, uuid: workspaceId)
        return Int(ref.dropFirst("\(V2HandleKind.workspace.rawValue):".count)) ?? 0
    }

    /// Releases the refs of workspaces a session restore displaced, newest
    /// first and only while nothing newer was minted, so restore reuses the
    /// launch placeholder's `workspace:1`. A caller that read the placeholder's
    /// ref before restore will find it naming the first restored workspace.
    func releaseNewestWorkspaceRefs(forWorkspaceUUIDs workspaceIds: [UUID]) {
        let kind = V2HandleKind.workspace
        var byUUID = v2RefByUUID[kind] ?? [:]
        var byRef = v2UUIDByRef[kind] ?? [:]
        var next = v2NextHandleOrdinal[kind] ?? 1
        let releasable = Set(workspaceIds)
        while next > 1,
              let uuid = byRef["\(kind.rawValue):\(next - 1)"],
              releasable.contains(uuid) {
            byRef.removeValue(forKey: "\(kind.rawValue):\(next - 1)")
            byUUID.removeValue(forKey: uuid)
            v2KnownRefs.remove("\(kind.rawValue):\(next - 1)")
            next -= 1
        }
        v2RefByUUID[kind] = byUUID
        v2UUIDByRef[kind] = byRef
        v2NextHandleOrdinal[kind] = next
    }

    /// UI-facing handle lookup for the Surface Details panel.
    ///
    /// Mints (or returns) the friendly `surface:N` / `tab:N` / `pane:M` /
    /// `workspace:X` / `window:Y` handles for a surface — the same numbers the
    /// CLI (`c11 identify`, `c11 tree`) exposes — plus a few human-relevant
    /// fields (tty, cwd, url, file). The operator opens this to answer "what
    /// number is this surface?" without dropping to the CLI. Minting on demand
    /// is intentional: a surface the CLI has never touched still gets a stable
    /// handle the operator can paste into a command.
    ///
    /// `@MainActor`-confined like the rest of the v2 ref maps; safe to call
    /// from UI (the panel is presented on the main actor).
    func surfaceHandleInfo(workspaceId: UUID, surfaceId: UUID) -> PanelHandleInfo {
        let panelRef = v2EnsureHandleRef(kind: .surface, uuid: surfaceId)
        let surfaceRef = LegacyWireAliases.legacyHandle(panelRef)
        let workspaceRef = v2EnsureHandleRef(kind: .workspace, uuid: workspaceId)

        var paneRef: String?
        var windowRef: String?
        var tty: String?
        var workingDirectory: String?
        var url: String?
        var filePath: String?

        if let located = AppDelegate.shared?.locateSurface(surfaceId: surfaceId) {
            windowRef = v2EnsureHandleRef(kind: .window, uuid: located.windowId)
            if let ws = located.workspaceManager.workspaces.first(where: { $0.id == located.workspaceId }) {
                for paneId in ws.bonsplitController.allPaneIds
                where ws.bonsplitController.tabs(inPane: paneId)
                    .contains(where: { ws.tabIdFromBonsplitTabId($0.id) == surfaceId }) {
                    paneRef = v2EnsureHandleRef(kind: .pane, uuid: paneId.id)
                    break
                }
                tty = ws.panelTTYNames[surfaceId]
                workingDirectory = ws.panelDirectories[surfaceId]
                if let panel = ws.panels[surfaceId] {
                    if let browser = panel as? BrowserPanel {
                        url = browser.currentURL?.absoluteString
                    }
                    if let markdown = panel as? MarkdownPanel {
                        filePath = markdown.filePath
                    }
                }
            }
        }

        let (metadata, _) = PanelMetadataStore.shared.getMetadata(
            workspaceId: workspaceId,
            surfaceId: surfaceId
        )
        let terminalType = metadata[MetadataKey.terminalType] as? String

        return PanelHandleInfo(
            surfaceRef: surfaceRef,
            panelRef: panelRef,
            paneRef: paneRef,
            workspaceRef: workspaceRef,
            windowRef: windowRef,
            terminalType: terminalType,
            tty: tty,
            workingDirectory: workingDirectory,
            url: url,
            filePath: filePath
        )
    }

    func v2RefreshKnownRefs() {
        guard isInitialSessionRestoreReady, !v2DidSeedKnownRefs,
              let app = AppDelegate.shared else { return }
        v2DidSeedKnownRefs = true
#if DEBUG
        debugKnownRefSeedCount += 1
#endif

        let windows = app.listMainWindowSummaries()
        for item in windows {
            _ = v2EnsureHandleRef(kind: .window, uuid: item.windowId)
            if let tm = app.workspaceManagerFor(windowId: item.windowId) {
                for group in tm.workspaceGroups {
                    _ = v2EnsureHandleRef(kind: .workspaceGroup, uuid: group.id)
                }
                for ws in tm.workspaces {
                    _ = v2EnsureHandleRef(kind: .workspace, uuid: ws.id)
                    for paneId in ws.bonsplitController.allPaneIds {
                        _ = v2EnsureHandleRef(kind: .pane, uuid: paneId.id)
                    }
                    for panelId in ws.panels.keys {
                        _ = v2EnsureHandleRef(kind: .surface, uuid: panelId)
                    }
                }
            }
        }
    }

    // MARK: - V2 Param Parsing

    nonisolated func v2String(_ params: [String: Any], _ key: String) -> String? {
        guard let raw = params[key] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func v2StringArray(_ params: [String: Any], _ key: String) -> [String]? {
        if let raw = params[key] as? [String] {
            let normalized = raw
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return normalized
        }
        if let raw = params[key] as? [Any] {
            let normalized = raw
                .compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return normalized
        }
        if let single = v2String(params, key) {
            return [single]
        }
        return nil
    }

    nonisolated func v2StringMap(_ params: [String: Any], _ key: String) -> [String: String]? {
        guard let raw = params[key] else { return nil }
        if let dict = raw as? [String: String] {
            return dict
        }
        if let anyDict = raw as? [String: Any] {
            var out: [String: String] = [:]
            for (k, value) in anyDict {
                guard let stringValue = value as? String else { continue }
                out[k] = stringValue
            }
            return out
        }
        return nil
    }

    func v2ActionKey(_ params: [String: Any], _ key: String = "action") -> String? {
        guard let action = v2String(params, key) else { return nil }
        return action.lowercased().replacingOccurrences(of: "-", with: "_")
    }

    nonisolated func v2RawString(_ params: [String: Any], _ key: String) -> String? {
        params[key] as? String
    }

    func v2UUID(_ params: [String: Any], _ key: String) -> UUID? {
        guard let s = v2String(params, key) else { return nil }
        if let uuid = UUID(uuidString: s) {
            return uuid
        }
        return v2ResolveHandleRef(s)
    }

    /// C11-576: one guard for every v2 method, run at each entry point before
    /// dispatch. A routing key whose value names nothing (a short ref from an
    /// earlier launch, an index, a name, an empty or non-string value) would
    /// otherwise read as absent and resolve to the selected workspace or the
    /// focused panel. Debug methods keep their own index-tolerant parsing.
    nonisolated func v2RejectUnresolvableTargetHandles(
        method: String,
        params: [String: Any]
    ) -> (code: String, message: String)? {
        // Before session restore completes the handlers answer not_ready and no
        // ref is minted yet; startup-independent methods take no target.
        guard isInitialSessionRestoreReady, !Self.isStartupIndependentV2Method(method),
              !method.hasPrefix("debug.") else { return nil }
        let known = v2KnownRefs
        guard let target = SocketPanelRefValidator.unresolvedTarget(
            params: params,
            isKnownHandle: { known.contains($0) || known.contains(LegacyWireAliases.canonicalHandle($0)) }
        ) else { return nil }
        let key = LegacyWireAliases.displayKey(target.key)
        if target.code == SocketPanelRefValidator.emptyRefCode {
            return (target.code, String(format: String(
                localized: "socket.target.empty",
                defaultValue: "%@ was provided but empty; commands with explicit targets never fall back to the selected or focused target."
            ), key))
        }
        return (target.code, String(format: String(
            localized: "socket.target.notFound",
            defaultValue: "Unknown %1$@: %2$@. Short refs last only for the current c11 process; commands with explicit targets never fall back to the selected or focused target."
        ), key, target.handle))
    }

    /// Commands using an explicit target never fall back to the focused target
    /// for a ref the caller named: an empty ref or one that no longer resolves
    /// to a live window, workspace, pane or surface is an error. Only an absent
    /// ref may take the documented default.
    func v2RejectUnresolvedTargetRefs(
        _ params: [String: Any],
        fallbackWorkspaceManager: WorkspaceManager? = nil
    ) -> V2CallResult? {
        let keys = ["window_id", "workspace_id", "pane_id", "surface_id", "tab_id", "panel_id"]
        for key in keys {
            switch SocketPanelRefValidator.classify(params[key]) {
            case .absent:
                continue
            case .empty:
                return .err(
                    code: SocketPanelRefValidator.emptyRefCode,
                    message: "\(LegacyWireAliases.displayKey(key)) was provided but empty; commands with explicit targets never fall back to the focused target",
                    data: ["key": LegacyWireAliases.displayKey(key)]
                )
            case .present(let handle):
                let isLive: Bool = v2MainSync {
                    guard let uuid = v2UUID(params, key) else { return false }
                    if let app = AppDelegate.shared {
                        switch key {
                        case "window_id":
                            if app.workspaceManagerFor(windowId: uuid) != nil { return true }
                        case "workspace_id":
                            if app.workspaceManagerFor(workspaceId: uuid) != nil { return true }
                        case "pane_id":
                            if v2LocatePane(uuid) != nil { return true }
                        default:
                            if app.locateSurface(surfaceId: uuid) != nil { return true }
                        }
                    }
                    guard let fallbackWorkspaceManager else { return false }
                    switch key {
                    case "workspace_id":
                        return fallbackWorkspaceManager.workspaces.contains { $0.id == uuid }
                    case "pane_id":
                        return fallbackWorkspaceManager.workspaces.contains { workspace in
                            workspace.bonsplitController.allPaneIds.contains { $0.id == uuid }
                        }
                    case "surface_id", "tab_id", "panel_id":
                        return fallbackWorkspaceManager.workspaces.contains { $0.panels[uuid] != nil }
                    default:
                        return false
                    }
                }
                if !isLive {
                    return .err(
                        code: "not_found",
                        message: "Unknown \(LegacyWireAliases.displayKey(key)): \(handle); commands with explicit targets never fall back to the focused target",
                        data: [key: handle]
                    )
                }
            }
        }
        return nil
    }

    func v2UUIDAny(_ raw: Any?) -> UUID? {
        guard let s = raw as? String else { return nil }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let uuid = UUID(uuidString: trimmed) {
            return uuid
        }
        return v2ResolveHandleRef(trimmed)
    }
    nonisolated func v2Bool(_ params: [String: Any], _ key: String) -> Bool? {
        if let b = params[key] as? Bool { return b }
        if let n = params[key] as? NSNumber { return n.boolValue }
        if let s = params[key] as? String {
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes", "on":
                return true
            case "0", "false", "no", "off":
                return false
            default:
                return nil
            }
        }
        return nil
    }

    func v2LocatePane(_ paneUUID: UUID) -> (windowId: UUID, workspaceManager: WorkspaceManager, workspace: Workspace, paneId: PaneID)? {
        guard let app = AppDelegate.shared else { return nil }
        let windows = app.listMainWindowSummaries()
        for item in windows {
            guard let tm = app.workspaceManagerFor(windowId: item.windowId) else { continue }
            for ws in tm.workspaces {
                if let paneId = ws.bonsplitController.allPaneIds.first(where: { $0.id == paneUUID }) {
                    return (item.windowId, tm, ws, paneId)
                }
            }
        }
        return nil
    }
    nonisolated func v2Int(_ params: [String: Any], _ key: String) -> Int? {
        if let i = params[key] as? Int { return i }
        if let n = params[key] as? NSNumber { return n.intValue }
        if let s = params[key] as? String { return Int(s) }
        return nil
    }

    func v2HasNonNullParam(_ params: [String: Any], _ key: String) -> Bool {
        guard let raw = params[key] else { return false }
        return !(raw is NSNull)
    }

    /// C11-165 COR-1: reject empty/absent surface refs on *write* commands
    /// before resolution, so an empty (`--surface ""`) or absent ref can
    /// never fall back to the operator-focused surface. `requiredAnyOf`
    /// must be the granularity-pinning key(s) (e.g. `surface_id` for
    /// surface metadata) — see `SocketSurfaceRefValidator`. Returns a
    /// rejection `V2CallResult`, or nil to proceed with resolution.
    func v2RejectInvalidSurfaceRef(
        _ params: [String: Any],
        targetKeys: [String],
        requiredAnyOf: [String]
    ) -> V2CallResult? {
        // (1) Pure emptiness/presence check (logic-suite testable seam).
        if let r = SocketPanelRefValidator.rejection(
            params: params, targetKeys: targetKeys, requiredAnyOf: requiredAnyOf
        ) {
            return .err(code: r.code, message: r.message, data: nil)
        }
        // (2) Resolvability: the pinning key is present & non-empty, but if it
        // does not resolve to a live handle the resolver's `?? focusedPanelId`
        // chain would still misroute. `requiredAnyOf` is the pinning key set.
        return v2RejectUnresolvedPin(params, pinningKeys: requiredAnyOf)
    }

    /// C11-165 COR-1 (companion to `v2RejectInvalidSurfaceRef`): after the
    /// pure emptiness/presence check passes, confirm at least one pinning ref
    /// actually RESOLVES to a live handle. Without this, a present-but-stale
    /// or garbage ref (e.g. `surface:999`, a typo) makes `v2UUID` return nil
    /// and the resolver's `?? focusedPanelId` chain falls back to the focused
    /// surface — the exact misroute COR-1 forbids. Must run on the main actor
    /// (`v2UUID` resolves handle refs against live state). Returns a not_found
    /// rejection, or nil to proceed.
    /// Canonical spellings for error text: `surface_id` / `tab_id` both read `panel_id`.
    nonisolated static func displayPinningKeys(_ keys: [String]) -> String {
        var seen: Set<String> = []
        return keys.map(LegacyWireAliases.displayKey).filter { seen.insert($0).inserted }
            .joined(separator: ", ")
    }

    func v2RejectUnresolvedPin(_ params: [String: Any], pinningKeys: [String]) -> V2CallResult? {
        let anyResolves = pinningKeys.contains { key in
            v2HasNonNullParam(params, key) && v2UUID(params, key) != nil
        }
        if anyResolves { return nil }
        return .err(
            code: "not_found",
            message: "panel ref did not resolve to a known handle (one of \(Self.displayPinningKeys(pinningKeys))); refusing to fall back to the focused panel",
            data: nil
        )
    }

    func v2StrictInt(_ params: [String: Any], _ key: String) -> Int? {
        v2StrictIntAny(params[key])
    }

    func v2StrictIntAny(_ raw: Any?) -> Int? {
        guard let raw else { return nil }

        if let numberValue = raw as? NSNumber {
            if CFGetTypeID(numberValue) == CFBooleanGetTypeID() {
                return nil
            }
            let doubleValue = numberValue.doubleValue
            guard doubleValue.isFinite, floor(doubleValue) == doubleValue else {
                return nil
            }
            return Int(exactly: doubleValue)
        }

        if let intValue = raw as? Int {
            return intValue
        }

        if let stringValue = raw as? String {
            return Int(stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        return nil
    }

    func v2PanelType(_ params: [String: Any], _ key: String) -> PanelType? {
        guard let s = v2String(params, key) else { return nil }
        return PanelType(rawValue: s.lowercased())
    }

    /// Reject creating a surface of a type the operator has disabled. Returns a
    /// `surface_type_disabled` error envelope when blocked, or `nil` to proceed.
    /// Terminal is never gated. Restore/snapshot bypasses this by calling the
    /// low-level `Workspace.newBrowser*`/`newMarkdown*` methods directly.
    func v2PanelTypeDenial(_ type: PanelType) -> V2CallResult? {
        guard !PanelTypeAvailability.isEnabled(type) else { return nil }
        return .err(
            code: "surface_type_disabled",
            message: PanelTypeAvailability.disabledMessage(for: type),
            data: ["type": type.rawValue]
        )
    }

    /// Validate and resolve a markdown file path from raw input.
    /// Returns nil on success (resolved path stored in `resolved`), or a V2CallResult error.
    func v2ValidateMarkdownPath(_ rawPath: String?, context: String, resolved: inout String?) -> V2CallResult? {
        guard let rawPath else {
            return .err(code: "invalid_params", message: "Missing --file for markdown \(context)", data: nil)
        }
        let expandedPath = NSString(string: rawPath).expandingTildeInPath
        let resolvedPath = NSString(string: expandedPath).standardizingPath
        guard resolvedPath.hasPrefix("/") else {
            return .err(code: "invalid_params", message: "Path must be absolute: \(resolvedPath)", data: ["path": resolvedPath])
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolvedPath, isDirectory: &isDir) else {
            return .err(code: "not_found", message: "File not found: \(resolvedPath)", data: ["path": resolvedPath])
        }
        guard !isDir.boolValue else {
            return .err(code: "invalid_params", message: "Path is a directory, not a file: \(resolvedPath)", data: ["path": resolvedPath])
        }
        guard FileManager.default.isReadableFile(atPath: resolvedPath) else {
            return .err(code: "permission_denied", message: "File not readable: \(resolvedPath)", data: ["path": resolvedPath])
        }
        resolved = resolvedPath
        return nil
    }

    /// Validate and resolve a `cwd` param for surface.split / pane.create.
    ///
    /// Outcomes encoded into `resolved`:
    /// - No `cwd` param, or the literal `"inherit"` → `resolved = nil`, return
    ///   `nil` (no error). A nil working directory falls through to the existing
    ///   inheritance chain (parent panel cwd → workspace cwd → $HOME).
    /// - A non-empty path → expanded, standardized, and checked: it must be
    ///   absolute, must exist, and must be a directory. On success `resolved`
    ///   holds the absolute directory path. On failure returns a `V2CallResult`
    ///   error so the spawn never silently falls back to $HOME.
    ///
    /// The validation logic itself lives in the pure, testable
    /// `CwdParamResolution.resolve(_:)` enum so it can be exercised from
    /// `c11LogicTests` without standing up a TerminalController; this method is
    /// the thin adapter that maps the outcome onto the socket result envelope.
    func v2ResolveCwdParam(_ params: [String: Any], resolved: inout String?) -> V2CallResult? {
        resolved = nil
        switch CwdParamResolution.resolve(params["cwd"]) {
        case .inherit:
            return nil
        case .path(let dir):
            resolved = dir
            return nil
        case .invalid(let code, let message, let path):
            let data: [String: Any]? = path.map { ["path": $0] }
            return .err(code: code, message: message, data: data)
        }
    }

    // MARK: - V2 Context Resolution

    func v2ResolveWorkspaceManager(params: [String: Any]) -> WorkspaceManager? {
        // Prefer explicit window_id routing. Fall back to global lookup by workspace_id/surface_id/tab_id,
        // then panel_id (pane.confirm and other panel-scoped methods), and
        // finally to the active window's TabManager.
        if let windowId = v2UUID(params, "window_id") {
            return v2MainSync { AppDelegate.shared?.workspaceManagerFor(windowId: windowId) }
        }
        if let wsId = v2UUID(params, "workspace_id") {
            if let tm = v2MainSync({ AppDelegate.shared?.workspaceManagerFor(workspaceId: wsId) }) {
                return tm
            }
        }
        if let surfaceId = v2UUID(params, "surface_id") ?? v2UUID(params, "tab_id") {
            if let tm = v2MainSync({ AppDelegate.shared?.locateSurface(surfaceId: surfaceId)?.workspaceManager }) {
                return tm
            }
        }
        // panel_id: for panel-scoped methods (pane.confirm) callers may pass
        // only the panel identity. Panel IDs are surface IDs today, so the
        // surface locator finds the owning TabManager even across windows.
        if let panelId = v2UUID(params, "panel_id") {
            if let tm = v2MainSync({ AppDelegate.shared?.locateSurface(surfaceId: panelId)?.workspaceManager }) {
                return tm
            }
        }
        return workspaceManager
    }

    func v2ResolveWindowId(workspaceManager: WorkspaceManager?) -> UUID? {
        guard let workspaceManager else { return nil }
        return v2MainSync { AppDelegate.shared?.windowId(for: workspaceManager) }
    }

    // MARK: - V2 Window Methods






    // MARK: - V2 Workspace Methods










    /// Resolve the Workspace referenced by `workspace_id`. Falls back to the
    /// currently selected workspace on the caller's TabManager if no explicit
    /// id is supplied. Returns nil when the workspace cannot be located.
    ///
    /// Performs a main-actor read to locate the Workspace instance; callers
    /// should mutate `workspace.metadata` via `v2MainSync` since `Workspace`
    /// is `@MainActor` (see `Workspace.swift` class declaration).
    func v2ResolveWorkspaceForMetadata(
        params: [String: Any]
    ) -> (workspaceManager: WorkspaceManager, workspaceId: UUID)? {
        // C11-251: callers reject a missing/empty `workspace_id` first; an
        // unresolvable one is "not found", never the selected workspace.
        guard let explicit = v2UUID(params, "workspace_id"),
              let workspaceManager = v2ResolveWorkspaceManager(params: params) else { return nil }
        return v2MainSync {
            guard workspaceManager.workspaces.contains(where: { $0.id == explicit }) else { return nil }
            return (workspaceManager, explicit)
        }
    }


    // MARK: - V2 Blueprint Methods (CMUX-37 Phase 2)




    // MARK: - V2 Snapshot Methods (CMUX-37 Phase 1)











    // MARK: - V2 Surface Methods

    func v2ResolveWorkspace(params: [String: Any], workspaceManager: WorkspaceManager) -> Workspace? {
        if let wsId = v2UUID(params, "workspace_id") {
            return workspaceManager.workspaces.first(where: { $0.id == wsId })
        }
        if let surfaceId = v2UUID(params, "surface_id") ?? v2UUID(params, "tab_id") {
            return workspaceManager.workspaces.first(where: { $0.panels[surfaceId] != nil })
        }
        guard let wsId = workspaceManager.selectedWorkspaceId else { return nil }
        return workspaceManager.workspaces.first(where: { $0.id == wsId })
    }





    // MARK: - Size-aware split policy helpers

    private func splitDirectionString(_ d: SplitDirection) -> String {
        switch d {
        case .left: return "left"
        case .right: return "right"
        case .up: return "up"
        case .down: return "down"
        }
    }

    /// Flip a split axis while keeping the insert side: left↔up, right↔down.
    private func flippedSplitDirection(_ d: SplitDirection) -> SplitDirection {
        switch d {
        case .left: return .up
        case .up: return .left
        case .right: return .down
        case .down: return .right
        }
    }

    /// Per-call escape hatch: `--allow-undersized` (alias `--force`).
    func splitForceFlag(_ params: [String: Any]) -> Bool {
        (v2Bool(params, "allow_undersized") ?? false) || (v2Bool(params, "force") ?? false)
    }

    enum SizeAwareSplitPlan {
        /// Create the split on `direction` (may differ from `requested` if flipped).
        case split(direction: SplitDirection, requested: SplitDirection, warning: String?)
        /// Add a tab to `paneId` instead of splitting.
        case panel(paneId: PaneID, warning: String?)
        /// Refuse with an actionable message.
        case refuse(message: String, data: [String: Any])
    }

    /// Apply the active pane-size policy to a split request. Main-actor only
    /// (callers are already inside `v2MainSync`).
    func planSizeAwareSplit(
        ws: Workspace,
        sourcePanelId: UUID,
        requested: SplitDirection,
        newIsTerminal: Bool,
        force: Bool
    ) -> SizeAwareSplitPlan {
        let requestedAxis: SplitAxis = requested.isHorizontal ? .horizontal : .vertical
        guard let eval = ws.evaluateSplitSize(
            sourcePanelId: sourcePanelId,
            requested: requestedAxis,
            newIsTerminal: newIsTerminal,
            force: force
        ) else {
            // Geometry not known yet — proceed as requested rather than block.
            return .split(direction: requested, requested: requested, warning: nil)
        }
        let decision = eval.decision
        let warning = AreaSizePolicy.warningText(for: decision, kindLabel: eval.kindLabel)
        switch decision.outcome {
        case .proceed(let axis):
            let applied = (axis == requestedAxis) ? requested : flippedSplitDirection(requested)
            return .split(direction: applied, requested: requested, warning: warning)
        case .addTab:
            return .panel(paneId: eval.targetPaneId, warning: warning)
        case .refuse:
            let paneRef = v2EnsureHandleRef(kind: .pane, uuid: eval.targetPaneId.id)
            let msg = AreaSizePolicy.refusalMessage(for: decision, kindLabel: eval.kindLabel, paneRefLabel: paneRef)
            let data: [String: Any] = [
                "pane_ref": paneRef,
                "requested_direction": splitDirectionString(requested),
                "resulting": [
                    "width": Int(decision.resultingChild.width.rounded()),
                    "height": Int(decision.resultingChild.height.rounded())
                ],
                "minimum": [
                    "width": Int(decision.minPoints.width.rounded()),
                    "height": Int(decision.minPoints.height.rounded())
                ]
            ]
            return .refuse(message: msg, data: data)
        }
    }

    /// Attach size-policy fields to a successful split / pane-create response.
    func annotateSizeOutcome(
        _ result: inout [String: Any],
        requested: SplitDirection,
        applied: SplitDirection,
        becamePanel: Bool,
        warning: String?
    ) {
        result["requested_direction"] = splitDirectionString(requested)
        result["applied_direction"] = splitDirectionString(applied)
        result["size_outcome"] = becamePanel ? "panel" : (requested == applied ? "split" : "flipped")
        result["size_warning"] = v2OrNull(warning)
    }











    // C11-26: shared scaffolding for the socket-worker-policy surface.* handlers.
    // The handlers run nonisolated; they capture the references they need on
    // @MainActor (Phase A) so the worker-side flow can read them without further
    // hops, and so result envelope strings produced by v2Ref are computed while
    // we are still safely on the main actor.

    struct PanelSendPhaseAResolved {
        let workspaceManager: WorkspaceManager
        let workspace: Workspace
        let terminalPanel: TerminalPanel
        let initialSurface: ghostty_surface_t?
        let workspaceId: UUID
        let panelId: UUID
        let workspaceIdString: String
        let panelIdString: String
        let callerPanelId: UUID?
        let callerTitle: String?
        let targetTitle: String
        let responseEnvelope: [String: Any]
    }

    enum PanelSendPhaseAOutcome {
        case ok(PanelSendPhaseAResolved)
        case err(V2CallResult)
    }

    @MainActor
    func resolveSurfaceSendTargets(params: [String: Any]) -> PanelSendPhaseAOutcome {
        guard isInitialSessionRestoreReady else {
            return .err(.err(code: "not_ready", message: Self.sessionNotReadyMessage, data: nil))
        }
        // Usually seeded at startup completion. This is an idempotent fallback
        // for direct callers; lifecycle hooks register later tab/area additions.
        v2RefreshKnownRefs()

        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(.err(code: "unavailable", message: "TabManager not available", data: nil))
        }
        guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
            return .err(.err(code: "not_found", message: "Workspace not found", data: nil))
        }

        // C11-173: an explicit surface_id that fails to resolve must be an error,
        // never a fallback. The old `v2UUID(...) ?? ws.focusedPanelId` meant an
        // empty string or a stale ref (`surface:999`) silently injected the
        // payload into whatever pane happened to be focused — usually the
        // caller's own. Only an *absent* surface_id may fall back to the focused
        // pane of the workspace the caller named (that is the `--workspace`-only
        // targeting form, still supported).
        //
        // The empty case reuses SocketSurfaceRefValidator's classification and
        // `empty_ref` code (C11-165 COR-1) so clients see one rejection contract
        // across every write, `send` included.
        let panelRefState = SocketPanelRefValidator.classify(params["surface_id"])
        let resolvedSurfaceId: UUID?
        let surfaceIdProvided: Bool
        switch panelRefState {
        case .empty:
            return .err(.err(
                code: SocketPanelRefValidator.emptyRefCode,
                message: "panel ref 'panel_id' was provided but empty — pass a concrete id (no focused-panel fallback)",
                data: nil
            ))
        case .present(let handle):
            guard let uuid = v2UUID(params, "surface_id") else {
                return .err(.err(
                    code: "not_found",
                    message: "Unknown panel: \(handle)",
                    data: ["surface_id": handle]
                ))
            }
            surfaceIdProvided = true
            resolvedSurfaceId = uuid
        case .absent:
            surfaceIdProvided = false
            resolvedSurfaceId = ws.focusedPanelId
        }
        guard let surfaceId = resolvedSurfaceId else {
            return .err(.err(code: "not_found", message: "No focused panel", data: nil))
        }

        // An explicit surface ref is a global handle. A caller inside workspace 1
        // sending to a pane in workspace 3 passes its own C11_WORKSPACE_ID as the
        // workspace default, so honour the surface it actually named and target
        // that surface's owning workspace.
        var targetWorkspace = ws
        if surfaceIdProvided,
           targetWorkspace.terminalPanel(for: surfaceId) == nil,
           let owner = workspaceManager.workspaces.first(where: { $0.panels[surfaceId] != nil }) {
            targetWorkspace = owner
        }

        guard let terminalPanel = targetWorkspace.terminalPanel(for: surfaceId) else {
            return .err(.err(code: "invalid_params", message: "Panel is not a terminal", data: ["surface_id": surfaceId.uuidString]))
        }

        // Match `flag_caller_panel_id` validation: caller attribution is an
        // identity UUID, not a target handle, and old callers arrive here as
        // `caller_surface_id` after wire canonicalization.
        let rawCaller = params["caller_surface_id"] as? String
            ?? params["caller_tab_id"] as? String
        let callerPanelId: UUID?
        if rawCaller == nil {
            callerPanelId = nil
        } else {
            let trimmedCaller = rawCaller!.trimmingCharacters(in: .whitespacesAndNewlines)
            callerPanelId = UUID(uuidString: trimmedCaller)
        }

        let callerTitle: String?
        if let callerPanelId {
            let caller = AppDelegate.shared?.workspaceContainingPanel(
                panelId: callerPanelId,
                preferredWorkspaceId: nil
            )
            callerTitle = caller.map {
                $0.workspace.panelTitle(panelId: callerPanelId)
                    ?? $0.workspace.panels[callerPanelId]?.displayTitle
            } ?? nil
        } else {
            callerTitle = nil
        }

        let targetTitle = targetWorkspace.panelTitle(panelId: surfaceId) ?? terminalPanel.displayTitle
        let windowId = v2ResolveWindowId(workspaceManager: workspaceManager)
        let envelope: [String: Any] = [
            "workspace_id": targetWorkspace.id.uuidString,
            "workspace_ref": v2Ref(kind: .workspace, uuid: targetWorkspace.id),
            "surface_id": surfaceId.uuidString,
            "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
            "window_id": v2OrNull(windowId?.uuidString),
            "window_ref": v2Ref(kind: .window, uuid: windowId)
        ]
        return .ok(PanelSendPhaseAResolved(
            workspaceManager: workspaceManager,
            workspace: targetWorkspace,
            terminalPanel: terminalPanel,
            initialSurface: terminalPanel.surface.surface,
            workspaceId: targetWorkspace.id,
            panelId: surfaceId,
            workspaceIdString: targetWorkspace.id.uuidString,
            panelIdString: surfaceId.uuidString,
            callerPanelId: callerPanelId,
            callerTitle: callerTitle,
            targetTitle: targetTitle,
            responseEnvelope: envelope
        ))
    }

    // C11-217: the legacy send family has the same third main-queue hazard as
    // the v2 surface handlers. Resolve the panel on main, wait for its native
    // surface on the socket worker, then return to main for the final
    // pointer-validity check and input injection.
    struct LegacyPanelSendTarget {
        let terminalPanel: TerminalPanel
        let workspaceId: UUID
        let surfaceId: UUID
        let targetTitle: String
    }

    nonisolated static func namedKeySubmits(_ keyName: String) -> Bool {
        let normalized = keyName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "enter" || normalized == "return"
    }

    enum LegacyPanelSendTargetOutcome {
        case ok(LegacyPanelSendTarget)
        case error(String)
    }

    @MainActor
    func resolveLegacySurfaceSendTarget(target: String?, missingTargetError: String?) -> LegacyPanelSendTargetOutcome {
        guard let workspaceManager else {
            return .error("ERROR: TabManager not available")
        }

        if let target {
            guard let terminalPanel = resolveTerminalPanel(from: target, workspaceManager: workspaceManager) else {
                return .error(missingTargetError ?? "ERROR: Surface not found")
            }
            guard let workspace = workspaceManager.workspaces.first(where: { $0.panels[terminalPanel.id] != nil }) else {
                return .error(missingTargetError ?? "ERROR: Surface not found")
            }
            return .ok(LegacyPanelSendTarget(
                terminalPanel: terminalPanel,
                workspaceId: workspace.id,
                surfaceId: terminalPanel.id,
                targetTitle: workspace.panelTitle(panelId: terminalPanel.id) ?? terminalPanel.displayTitle
            ))
        }

        guard let selectedId = workspaceManager.selectedWorkspaceId,
              let workspace = workspaceManager.workspaces.first(where: { $0.id == selectedId }),
              let terminalPanel = workspace.focusedTerminalPanel else {
            return .error("ERROR: No focused terminal")
        }
        return .ok(LegacyPanelSendTarget(
            terminalPanel: terminalPanel,
            workspaceId: workspace.id,
            surfaceId: terminalPanel.id,
            targetTitle: workspace.panelTitle(panelId: terminalPanel.id) ?? terminalPanel.displayTitle
        ))
    }

    nonisolated func resolveLegacySurfaceSendTargetOffMain(
        target: String?,
        missingTargetError: String?
    ) -> LegacyPanelSendTargetOutcome {
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                resolveLegacySurfaceSendTarget(target: target, missingTargetError: missingTargetError)
            }
        }

        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var outcome: LegacyPanelSendTargetOutcome = .error("ERROR: TabManager not available")
        Task { @MainActor in
            defer { semaphore.signal() }
            outcome = resolveLegacySurfaceSendTarget(target: target, missingTargetError: missingTargetError)
        }
        semaphore.wait()
        return outcome
    }

    enum LegacyPanelSendOperation {
        case text(String)
        case key(String)
    }

    nonisolated func performLegacySurfaceSendOffMain(
        target: String?,
        missingTargetError: String?,
        operation: LegacyPanelSendOperation
    ) -> String {
        switch resolveLegacySurfaceSendTargetOffMain(
            target: target,
            missingTargetError: missingTargetError
        ) {
        case .error(let message):
            return message
        case .ok(let resolved):
            guard let surface = waitForTerminalSurfaceOffMain(resolved.terminalPanel, waitUpTo: 2.0) else {
                return "ERROR: Surface not ready"
            }

            let semaphore = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var result = "ERROR: Failed to send input"
            nonisolated(unsafe) var didSend = false
            nonisolated(unsafe) var eventKind: String?
            nonisolated(unsafe) var eventText = ""
            Task { @MainActor in
                defer { semaphore.signal() }
                guard resolved.terminalPanel.surface.surface == surface else {
                    result = "ERROR: Surface not ready"
                    return
                }

                switch operation {
                case .text(let text):
                    let unescaped = text
                        .replacingOccurrences(of: "\\n", with: "\r")
                        .replacingOccurrences(of: "\\r", with: "\r")
                        .replacingOccurrences(of: "\\t", with: "\t")
                    eventKind = "text"
                    eventText = unescaped
                    for char in unescaped {
                        if char.unicodeScalars.count == 1,
                           let scalar = char.unicodeScalars.first,
                           handleControlScalar(scalar, surface: surface) {
                            didSend = true
                            continue
                        }
                        sendTextEvent(surface: surface, text: String(char))
                        didSend = true
                    }
                    result = "OK"
                case .key(let keyName):
                    eventKind = "key"
                    eventText = keyName
                    if sendNamedKey(surface, keyName: keyName, stillLive: { [weak panel = resolved.terminalPanel] in panel?.surface.surface }) {
                        didSend = true
                        result = "OK"
                    } else {
                        result = "ERROR: Unknown key '\(keyName)'"
                    }
                }
            }
            semaphore.wait()
            if didSend, let eventKind {
                EventEmitter.shared.emitPanelInputSent(
                    workspace: resolved.workspaceId,
                    surface: resolved.surfaceId,
                    callerPanelId: nil,
                    callerTitle: nil,
                    targetTitle: resolved.targetTitle,
                    kind: eventKind,
                    text: eventText,
                    submitted: eventKind == "text"
                        ? eventText.contains("\r")
                        : Self.namedKeySubmits(eventText)
                )
            }
            return result
        }
    }

    // Off-main variant of waitForTerminalSurface: the worker thread blocks on a
    // semaphore while NotificationCenter observers (registered with queue: .main)
    // fire on the still-free main queue. The legacy waitForTerminalSurface goes
    // through v2AwaitCallback whose main-thread branch nests CFRunLoopRun inside
    // an outer DispatchQueue.main.sync block — that is the C11-26 deadlock; this
    // off-main variant avoids the nested run loop entirely.
    nonisolated func waitForTerminalSurfaceOffMain(_ terminalPanel: TerminalPanel, waitUpTo timeout: TimeInterval) -> ghostty_surface_t? {
        // Off-main reads of `TerminalSurface.surface` are intentional here: the
        // property is a pointer-sized value (Darwin guarantees naturally aligned
        // word loads/stores are atomic), so a torn read is not possible. The
        // post-observer recheck below closes the observer-registration race
        // window — without it, an attach that fires between the first read and
        // observer install would never wake the semaphore. If
        // `TerminalSurface.surface` is ever migrated to `@MainActor` isolation,
        // this helper must be revisited (the off-main reads would then violate
        // actor isolation and need to round-trip via Task { @MainActor in ... }).
        if let surface = terminalPanel.surface.surface { return surface }
        let terminalSurface = terminalPanel.surface
        terminalSurface.requestBackgroundSurfaceStartIfNeeded()
        #if DEBUG
        dlog("v2.send_text waiting for surface attach (slow path) — backgroundSurfaceStartIfNeeded re-dispatched async")
        #endif

        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        nonisolated(unsafe) var done = false
        let signalOnce: () -> Void = {
            lock.lock()
            let alreadyDone = done
            done = true
            lock.unlock()
            if !alreadyDone { semaphore.signal() }
        }

        let readyObserver = NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: terminalSurface,
            queue: .main
        ) { _ in
            signalOnce()
        }
        let hostedViewObserver = NotificationCenter.default.addObserver(
            forName: .terminalSurfaceHostedViewDidMoveToWindow,
            object: terminalSurface,
            queue: .main
        ) { _ in
            if terminalSurface.surface != nil {
                signalOnce()
            }
        }

        if terminalSurface.surface != nil {
            signalOnce()
        }

        _ = semaphore.wait(timeout: .now() + timeout)
        NotificationCenter.default.removeObserver(readyObserver)
        NotificationCenter.default.removeObserver(hostedViewObserver)
        return terminalPanel.surface.surface
    }





    // MARK: - M7 title bar





    // Call once on demand with caller-owned bounded buffers. No borrowed native
    // memory escapes; copied prompt bytes are transient classifier input and
    // never enter a response, log, or persistent store. `harness` is the
    // panel's terminal type: a Grok panel also reads the screen's bottom rows,
    // where its composer stays while the cursor is parked elsewhere, and a
    // Claude Code, Codex, OpenCode or Pi panel reads them when a wide screen
    // clipped the cursor window.
    @MainActor
    func capturePromptInputRegion(surface: ghostty_surface_t, harness: String?, forSupervisor: Bool = false) -> PromptRegionSnapshot? {
        Self.capturePromptInputRegion(harness: harness, forSupervisor: forSupervisor) { anchor in
            switch anchor {
            case .cursor:
                return readPromptRegion(surface: surface, anchor: "cursor", read: ghostty_surface_try_read_prompt_region)
            case .bottom:
                return readPromptRegion(surface: surface, anchor: "bottom", read: ghostty_surface_try_read_prompt_region_bottom)
            }
        }
    }

    /// Which native window a prompt read takes.
    enum PromptRegionAnchor: Equatable {
        case cursor
        case bottom
    }

    /// The capture's reads, with the native screen behind `read`. The cursor
    /// window first; the bottom window for a Grok or Claude Code panel, a Pi
    /// supervisor read, or a Codex, OpenCode or Pi panel whose cursor window
    /// came back clipped. Nothing is classified here. Pure, so a read of hc's
    /// paint off the main thread takes the same windows (C11H-306).
    nonisolated static func capturePromptInputRegion(
        harness: String?,
        forSupervisor: Bool,
        read: (PromptRegionAnchor) -> PromptRegionSnapshot?
    ) -> PromptRegionSnapshot? {
        guard var snapshot = read(.cursor) else { return nil }
        if PromptInputClassifier.readsScreenBottom(harness: harness, forSupervisor: forSupervisor)
            || PromptInputClassifier.readsScreenBottom(harness: harness, afterCursorRead: snapshot)
            || PromptInputClassifier.readsClaudeDialogBottom(harness: harness),
           let bottom = read(.bottom) {
            snapshot.screenBottom = PromptRegionRows(
                complete: bottom.complete,
                rows: bottom.rows,
                cells: bottom.cells,
                text: bottom.text,
                wrapFlags: bottom.wrapFlags
            )
        }
        return snapshot
    }

    @MainActor
    private func readPromptRegion(
        surface: ghostty_surface_t,
        anchor: String,
        read: (
            ghostty_surface_t,
            UnsafeMutablePointer<ghostty_prompt_region_s>,
            UnsafeMutablePointer<ghostty_prompt_region_row_s>, UInt,
            UnsafeMutablePointer<ghostty_prompt_region_cell_s>, UInt,
            UnsafeMutablePointer<CChar>, UInt
        ) -> ghostty_text_read_status_e
    ) -> PromptRegionSnapshot? {
        var native = ghostty_prompt_region_s()
        var nativeRows = [ghostty_prompt_region_row_s](
            repeating: ghostty_prompt_region_row_s(), count: PromptInputClassifier.maxRows
        )
        var nativeCells = [ghostty_prompt_region_cell_s](
            repeating: ghostty_prompt_region_cell_s(), count: PromptInputClassifier.maxCells
        )
        var nativeText = [CChar](repeating: 0, count: PromptInputClassifier.maxTextBytes)

        let nativeStart = DispatchTime.now().uptimeNanoseconds
        let status = nativeRows.withUnsafeMutableBufferPointer { rowBuffer in
            nativeCells.withUnsafeMutableBufferPointer { cellBuffer in
                nativeText.withUnsafeMutableBufferPointer { textBuffer in
                    read(
                        surface,
                        &native,
                        rowBuffer.baseAddress!, UInt(rowBuffer.count),
                        cellBuffer.baseAddress!, UInt(cellBuffer.count),
                        textBuffer.baseAddress!, UInt(textBuffer.count)
                    )
                }
            }
        }
        let nativeEnded = DispatchTime.now().uptimeNanoseconds
        guard status == GHOSTTY_TEXT_READ_OK else {
            #if DEBUG
            dlog("terminal.input_state.native anchor=\(anchor) status=\(status.rawValue) ms=\(Double(nativeEnded - nativeStart) / 1e6)")
            #endif
            return nil
        }
        let snapshot = PromptRegionNativeImport.snapshot(
            native: native,
            rows: nativeRows,
            cells: nativeCells,
            text: nativeText
        )
        #if DEBUG
        dlog("terminal.input_state.native anchor=\(anchor) status=ok rows=\(native.row_count) cells=\(native.cell_count) bytes=\(native.text_len) ms=\(Double(nativeEnded - nativeStart) / 1e6)")
        #endif
        return snapshot
    }

    // Native text allocation/formatting and byte ownership are main-thread work.
    // try_read_text bounds lock acquisition ONLY: after OK acquisition native
    // formatting and this byte copy still scale with the requested text size.
    @MainActor
    func captureTerminalReadBytes(
        surface: ghostty_surface_t,
        includeScrollback: Bool,
        isAbandoned: () -> Bool,
        regions: [ghostty_point_tag_e]? = nil,
        read: (ghostty_surface_t, ghostty_selection_s, UnsafeMutablePointer<ghostty_text_s>) -> ghostty_text_read_status_e = ghostty_surface_try_read_text,
        free: (ghostty_surface_t, UnsafeMutablePointer<ghostty_text_s>) -> Void = ghostty_surface_free_text
    ) -> Result<TerminalReadBytes, V2CallResult> {
        var bytes = TerminalReadBytes()
        // `regions` overrides the default set (C11H-261 reads ACTIVE alone:
        // the bottom of the terminal, wherever the operator has scrolled).
        let tags = regions ?? (includeScrollback
            ? [GHOSTTY_POINT_SCREEN, GHOSTTY_POINT_SURFACE, GHOSTTY_POINT_ACTIVE]
            : [GHOSTTY_POINT_VIEWPORT])
        for tag in tags {
            guard !isAbandoned() else { return .failure(Self.terminalReadTimeout()) }
            let selection = ghostty_selection_s(
                top_left: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
                bottom_right: ghostty_point_s(tag: tag, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
                rectangle: false
            )
            var native = ghostty_text_s()
#if DEBUG
            let nativeStart = ProcessInfo.processInfo.systemUptime
#endif
            let status = read(surface, selection, &native)
#if DEBUG
            let nativeMs = (ProcessInfo.processInfo.systemUptime - nativeStart) * 1000
            dlog("terminal.read.native tag=\(tag.rawValue) status=\(status.rawValue) ms=\(nativeMs)")
#endif
            if status == GHOSTTY_TEXT_READ_BUSY {
                return .failure(.err(code: "busy", message: String(localized: "socket.terminalRead.busy", defaultValue: "Terminal text is busy; retry the read"), data: nil))
            }
            guard status == GHOSTTY_TEXT_READ_OK else { continue }
            // Only OK owns an allocation. Free on main even if the caller timed
            // out during native formatting. No native pointer leaves this scope.
            let copied: Data
            do {
                defer { free(surface, &native) }
#if DEBUG
                let copyStart = ProcessInfo.processInfo.systemUptime
#endif
                copied = native.text.map { Data(bytes: $0, count: Int(native.text_len)) } ?? Data()
#if DEBUG
                dlog("terminal.read.copy bytes=\(copied.count) ms=\((ProcessInfo.processInfo.systemUptime - copyStart) * 1000)")
#endif
            }
            switch tag {
            case GHOSTTY_POINT_VIEWPORT: bytes.viewport = copied
            case GHOSTTY_POINT_SCREEN: bytes.screen = copied
            case GHOSTTY_POINT_SURFACE: bytes.history = copied
            default: bytes.active = copied
            }
        }
        return .success(bytes)
    }

    nonisolated static func terminalReadTimeout() -> V2CallResult {
        .err(code: "timeout", message: String(localized: "socket.terminalRead.timeout", defaultValue: "Terminal read timed out"), data: nil)
    }

    func readTerminalTextBase64(terminalPanel: TerminalPanel, includeScrollback: Bool = false, lineLimit: Int? = nil) -> String {
        guard let surface = terminalPanel.surface.surface else { return "ERROR: Terminal surface not found" }

        func readSelectionText(pointTag: ghostty_point_tag_e) -> String? {
            let topLeft = ghostty_point_s(
                tag: pointTag,
                coord: GHOSTTY_POINT_COORD_TOP_LEFT,
                x: 0,
                y: 0
            )
            let bottomRight = ghostty_point_s(
                tag: pointTag,
                coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT,
                x: 0,
                y: 0
            )
            let selection = ghostty_selection_s(
                top_left: topLeft,
                bottom_right: bottomRight,
                rectangle: false
            )

            var text = ghostty_text_s()
            guard ghostty_surface_read_text(surface, selection, &text) else {
                return nil
            }
            defer {
                ghostty_surface_free_text(surface, &text)
            }

            guard let ptr = text.text, text.text_len > 0 else {
                return ""
            }
            let rawData = Data(bytes: ptr, count: Int(text.text_len))
            return String(decoding: rawData, as: UTF8.self)
        }

        var output: String
        if includeScrollback {
            func candidateScore(_ text: String) -> (lines: Int, bytes: Int) {
                let lines = text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count
                return (lines, text.utf8.count)
            }

            // Read all available regions and pick the most complete candidate.
            // Different point tags can lose different rows around resize/reflow boundaries.
            let screen = readSelectionText(pointTag: GHOSTTY_POINT_SCREEN)
            let history = readSelectionText(pointTag: GHOSTTY_POINT_SURFACE)
            let active = readSelectionText(pointTag: GHOSTTY_POINT_ACTIVE)

            var candidates: [String] = []
            if let screen {
                candidates.append(screen)
            }
            if history != nil || active != nil {
                var merged = history ?? ""
                if let active {
                    if !merged.isEmpty, !merged.hasSuffix("\n"), !active.isEmpty {
                        merged.append("\n")
                    }
                    merged.append(active)
                }
                candidates.append(merged)
            }

            if let best = candidates.max(by: { lhs, rhs in
                let left = candidateScore(lhs)
                let right = candidateScore(rhs)
                if left.lines != right.lines {
                    return left.lines < right.lines
                }
                return left.bytes < right.bytes
            }) {
                output = best
            } else {
                return "ERROR: Failed to read terminal text"
            }
        } else {
            guard let viewport = readSelectionText(pointTag: GHOSTTY_POINT_VIEWPORT) else {
                return "ERROR: Failed to read terminal text"
            }
            output = viewport
        }

        if let lineLimit {
            output = tailTerminalLines(output, maxLines: lineLimit)
        }

        let base64 = output.data(using: .utf8)?.base64EncodedString() ?? ""
        return "OK \(base64)"
    }

    private struct PasteboardItemSnapshot {
        let representations: [(type: NSPasteboard.PasteboardType, data: Data)]
    }

    private func snapshotPasteboardItems(_ pasteboard: NSPasteboard) -> [PasteboardItemSnapshot] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        return items.map { item in
            let representations = item.types.compactMap { type -> (type: NSPasteboard.PasteboardType, data: Data)? in
                guard let data = item.data(forType: type) else { return nil }
                return (type: type, data: data)
            }
            return PasteboardItemSnapshot(representations: representations)
        }
    }

    private func restorePasteboardItems(
        _ snapshots: [PasteboardItemSnapshot],
        to pasteboard: NSPasteboard
    ) {
        _ = pasteboard.clearContents()
        guard !snapshots.isEmpty else { return }

        let restoredItems = snapshots.compactMap { snapshot -> NSPasteboardItem? in
            guard !snapshot.representations.isEmpty else { return nil }
            let item = NSPasteboardItem()
            for representation in snapshot.representations {
                item.setData(representation.data, forType: representation.type)
            }
            return item
        }
        guard !restoredItems.isEmpty else { return }
        _ = pasteboard.writeObjects(restoredItems)
    }

    private func readGeneralPasteboardString(_ pasteboard: NSPasteboard) -> String? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL],
           let firstURL = urls.first,
           firstURL.isFileURL {
            return firstURL.path
        }
        if let value = pasteboard.string(forType: .string) {
            return value
        }
        return pasteboard.string(forType: NSPasteboard.PasteboardType("public.utf8-plain-text"))
    }

    private func readTerminalTextFromVTExportForSnapshot(
        terminalPanel: TerminalPanel,
        lineLimit: Int?
    ) -> String? {
        let pasteboard = NSPasteboard.general
        let snapshot = snapshotPasteboardItems(pasteboard)
        defer {
            restorePasteboardItems(snapshot, to: pasteboard)
        }

        let initialChangeCount = pasteboard.changeCount
        guard terminalPanel.performBindingAction("write_screen_file:copy,vt") else {
            return nil
        }
        guard pasteboard.changeCount != initialChangeCount else {
            return nil
        }
        guard let exportedPath = Self.normalizedExportedScreenPath(readGeneralPasteboardString(pasteboard)) else {
            return nil
        }

        let fileURL = URL(fileURLWithPath: exportedPath)
        defer {
            if Self.shouldRemoveExportedScreenFile(fileURL: fileURL) {
                try? FileManager.default.removeItem(at: fileURL)
                if Self.shouldRemoveExportedScreenDirectory(fileURL: fileURL) {
                    try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
                }
            }
        }

        guard let data = try? Data(contentsOf: fileURL),
              var output = String(data: data, encoding: .utf8) else {
            return nil
        }
        if let lineLimit {
            output = tailTerminalLines(output, maxLines: lineLimit)
        }
        return output
    }

    func readTerminalTextForSnapshot(
        terminalPanel: TerminalPanel,
        includeScrollback: Bool = false,
        lineLimit: Int? = nil
    ) -> String? {
        if includeScrollback,
           let vtOutput = readTerminalTextFromVTExportForSnapshot(
               terminalPanel: terminalPanel,
               lineLimit: lineLimit
           ) {
            return vtOutput
        }

        let response = readTerminalTextBase64(
            terminalPanel: terminalPanel,
            includeScrollback: includeScrollback,
            lineLimit: lineLimit
        )
        guard response.hasPrefix("OK ") else { return nil }
        let base64 = String(response.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        if base64.isEmpty {
            return ""
        }
        guard let data = Data(base64Encoded: base64),
              let decoded = String(data: data, encoding: .utf8) else {
            return nil
        }
        return decoded
    }

    func readTerminalTextForSessionSnapshot(
        terminalPanel: TerminalPanel,
        includeScrollback: Bool = false,
        lineLimit: Int? = nil
    ) -> String? {
        readTerminalTextForSnapshot(
            terminalPanel: terminalPanel,
            includeScrollback: includeScrollback,
            lineLimit: lineLimit
        )
    }





    // MARK: - V2 Surface Metadata (Module 2)



    /// Sync render state when title, description, terminal type, activity, icon,
    /// or color changes through M2's metadata API.
    func applyTitleDescriptionSideEffects(
        workspaceId: UUID,
        surfaceId: UUID,
        workspaceManager: WorkspaceManager,
        applied: [String: Bool],
        removedKeys: Set<String> = [],
        autoExpand: Bool
    ) {
        let titleApplied = applied[MetadataKey.title] == true || removedKeys.contains(MetadataKey.title)
        let descriptionApplied = applied[MetadataKey.description] == true || removedKeys.contains(MetadataKey.description)
        let terminalTypeApplied = applied[MetadataKey.terminalType] == true || removedKeys.contains(MetadataKey.terminalType)
        let activityApplied = applied[MetadataKey.activity] == true || removedKeys.contains(MetadataKey.activity)
        let modelApplied = [MetadataKey.model, MetadataKey.modelLabel]
            .contains { applied[$0] == true || removedKeys.contains($0) }
        let iconApplied = applied[MetadataKey.icon] == true || removedKeys.contains(MetadataKey.icon)
        let colorApplied = applied[MetadataKey.color] == true || removedKeys.contains(MetadataKey.color)
        let mailboxAddressApplied = applied[MetadataKey.mailboxAddress] == true
            || removedKeys.contains(MetadataKey.mailboxAddress)
        guard titleApplied || descriptionApplied || terminalTypeApplied || activityApplied || modelApplied
            || iconApplied || colorApplied || mailboxAddressApplied else { return }
        let resolvedActivity: SidebarActivityState? = if activityApplied {
            (PanelMetadataStore.shared.getMetadata(workspaceId: workspaceId, surfaceId: surfaceId)
                .metadata[MetadataKey.activity] as? String)
                .flatMap(SidebarActivityState.init(rawValue:))
        } else {
            nil
        }
        v2MainSync {
            guard let ws = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else { return }
            if titleApplied {
                ws.syncPanelTitleFromMetadata(panelId: surfaceId)
            }
            if descriptionApplied || mailboxAddressApplied {
                // The bar (and its height) follows the description and the
                // mailbox address; publish so it shows, updates and hides
                // without waiting on unrelated state.
                GraphChurnMeter.note(.metadataSend)
                ws.objectWillChange.send()
            }
            if descriptionApplied && autoExpand {
                ws.maybeAutoExpandTitleBar(panelId: surfaceId)
            }
            if activityApplied {
                ws.setDerivedActivity(resolvedActivity, forSurface: surfaceId)
            }
            if terminalTypeApplied {
                ws.syncSurfacePanelActivityStateForPanel(surfaceId)
            }
            if descriptionApplied || modelApplied || titleApplied {
                ws.syncSurfacePanelDetailForPanel(surfaceId)
            }
            if iconApplied {
                ws.syncPanelIconFromMetadata(panelId: surfaceId)
            }
            if colorApplied {
                ws.syncPanelColorFromMetadata(panelId: surfaceId)
            }
        }
    }



    // MARK: - Mailbox cross-workspace resolution


    func mailboxCandidatePayload(
        _ surfaces: [MailboxGlobalResolver.PanelRecord]
    ) -> [[String: Any]] {
        surfaces.map { surface in
            [
                "workspace_id": surface.workspaceId.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: surface.workspaceId),
                "surface_id": surface.surfaceId.uuidString,
                "name": surface.name
            ]
        }
    }

    func buildMetadataOkPayload(
        workspaceId: UUID,
        surfaceId: UUID,
        workspaceManager: WorkspaceManager,
        result: PanelMetadataStore.WriteResult
    ) -> [String: Any] {
        var appliedAny: [String: Any] = [:]
        for (k, v) in result.applied { appliedAny[k] = v }
        var reasonsAny: [String: Any] = [:]
        for (k, v) in result.reasons { reasonsAny[k] = v }
        let windowId = v2ResolveWindowId(workspaceManager: workspaceManager)
        var payload: [String: Any] = [
            "workspace_id": workspaceId.uuidString,
            "workspace_ref": v2Ref(kind: .workspace, uuid: workspaceId),
            "surface_id": surfaceId.uuidString,
            "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
            "window_id": v2OrNull(windowId?.uuidString),
            "window_ref": v2Ref(kind: .window, uuid: windowId),
            "applied": appliedAny,
            "reasons": reasonsAny,
            "metadata": result.metadata,
            "metadata_sources": result.sources
        ]
        // C11-586: this write took its mailbox address from other panels.
        if !result.mailboxAddressTakenFrom.isEmpty {
            payload["mailbox_address_taken_from"] = result.mailboxAddressTakenFrom.map { holder -> [String: Any] in
                [
                    "panel_id": holder.surfaceId.uuidString,
                    "panel_ref": v2Ref(kind: .surface, uuid: holder.surfaceId),
                    "workspace_id": holder.workspaceId.uuidString,
                    "workspace_ref": v2Ref(kind: .workspace, uuid: holder.workspaceId),
                    "title": v2OrNull(holder.title),
                ]
            }
        }
        return payload
    }

    // MARK: - V2 Pane Methods



    enum V2AreaResizeDirection: String {
        case left
        case right
        case up
        case down

        var splitOrientation: String {
            switch self {
            case .left, .right:
                return "horizontal"
            case .up, .down:
                return "vertical"
            }
        }

        /// A split controls the target pane's right/bottom edge when target is first child,
        /// and left/top edge when target is second child.
        var requiresAreaInFirstChild: Bool {
            switch self {
            case .right, .down:
                return true
            case .left, .up:
                return false
            }
        }

        /// Positive value moves divider toward second child (right/down).
        var dividerDeltaSign: CGFloat {
            requiresAreaInFirstChild ? 1 : -1
        }
    }

    struct V2AreaResizeCandidate {
        let splitId: UUID
        let orientation: String
        let areaInFirstChild: Bool
        let dividerPosition: CGFloat
        let axisPixels: CGFloat
    }

    struct V2AreaResizeTrace {
        let containsTarget: Bool
        let bounds: CGRect
    }







    // MARK: - V2 Pane Metadata (CMUX-11 Phase 2)

    /// Resolve the (workspaceId, paneId) pair for a pane-metadata call.
    /// Runs its bonsplit read on main (minimum needed) and returns the tab
    /// manager for downstream use. The actual `PaneMetadataStore` mutation
    /// happens off-main on the store's own serial queue.
    func v2ResolvePaneForMetadata(
        params: [String: Any]
    ) -> (workspaceId: UUID, paneId: UUID, workspaceManager: WorkspaceManager)? {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return nil
        }
        return v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                return nil
            }
            if let paneUUID = v2UUID(params, "pane_id") {
                guard ws.bonsplitController.allPaneIds.contains(where: { $0.id == paneUUID }) else {
                    return nil
                }
                return (ws.id, paneUUID, workspaceManager)
            }
            // Fallback: default to the workspace's focused pane.
            if let focused = ws.bonsplitController.focusedPaneId {
                return (ws.id, focused.id, workspaceManager)
            }
            return nil
        }
    }




    func buildPaneMetadataOkPayload(
        workspaceId: UUID,
        paneId: UUID,
        workspaceManager: WorkspaceManager,
        result: PanelMetadataStore.WriteResult,
        includePriorValues: Bool
    ) -> [String: Any] {
        var appliedAny: [String: Any] = [:]
        for (k, v) in result.applied { appliedAny[k] = v }
        var reasonsAny: [String: Any] = [:]
        for (k, v) in result.reasons { reasonsAny[k] = v }
        let windowId = v2ResolveWindowId(workspaceManager: workspaceManager)
        var payload: [String: Any] = [
            "workspace_id": workspaceId.uuidString,
            "workspace_ref": v2Ref(kind: .workspace, uuid: workspaceId),
            "pane_id": paneId.uuidString,
            "pane_ref": v2Ref(kind: .pane, uuid: paneId),
            "window_id": v2OrNull(windowId?.uuidString),
            "window_ref": v2Ref(kind: .window, uuid: windowId),
            "applied": appliedAny,
            "reasons": reasonsAny,
            "metadata": result.metadata,
            "metadata_sources": result.sources
        ]
        if includePriorValues {
            payload["prior_values"] = result.priorValues
        }
        return payload
    }




    // MARK: - V2 Conversation Methods (C11-24)

    /// Strict surface UUID resolution for conversation commands.
    /// **No focused-fallback** — see plan §"CLI surface" and the env-loss
    /// footgun the architecture exists to fix.
    func v2ResolveSurfaceForConversation(
        params: [String: Any]
    ) -> Result<UUID, V2CallResult> {
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .failure(.err(
                code: "missing_surface",
                message: "panel_id required (no focused-fallback for conversation commands)",
                data: nil
            ))
        }
        return .success(surfaceId)
    }

    /// Resolve the exact runtime-capture target against this app instance's
    /// live model. Unlike general conversation commands this accepts only a
    /// literal UUID from the target subprocess environment: no handle refs,
    /// focused fallback, stale snapshot ids, or non-terminal panels.
    func v2ResolveLiveTerminalSurfaceForRuntimeCapture(
        params: [String: Any]
    ) -> Result<UUID, V2CallResult> {
        guard let rawSurfaceId = v2String(params, "surface_id"), !rawSurfaceId.isEmpty else {
            return .failure(.err(
                code: "missing_surface",
                message: "panel_id required for runtime capture",
                data: nil
            ))
        }
        guard let surfaceId = UUID(uuidString: rawSurfaceId) else {
            return .failure(.err(
                code: "invalid_surface",
                message: "runtime capture panel_id must be a UUID",
                data: nil
            ))
        }
        guard let app = AppDelegate.shared,
              let located = app.locateSurface(surfaceId: surfaceId),
              let workspace = located.workspaceManager.workspaces.first(where: { $0.id == located.workspaceId }),
              let panel = workspace.panels[surfaceId] else {
            return .failure(.err(
                code: "stale_surface",
                message: "panel_id is not present in this c11 instance",
                data: ["surface_id": surfaceId.uuidString]
            ))
        }
        guard let terminalPanel = panel as? TerminalPanel else {
            return .failure(.err(
                code: "surface_not_terminal",
                message: "runtime capture requires a terminal panel",
                data: ["surface_id": surfaceId.uuidString]
            ))
        }
        let liveness = HCProcessAdmission.captureLiveness(
            identity: terminalPanel.hcIdentity, panelID: surfaceId,
            inventory: SocketCommandContext.current?.hcInventory
        )
        if liveness == .pending {
            return .failure(.err(code: "hc_inventory_pending", message: String(
                localized: "hc.admission.pending", defaultValue: "Terminal inventory is not ready. Retry this request."),
                data: ["retryable": true, "pre_dispatch": true]))
        }
        guard liveness == .live || (liveness == .unmanaged && terminalPanel.surface.surface != nil) else {
            return .failure(.err(
                code: "surface_not_live",
                message: "terminal panel is not live",
                data: ["surface_id": surfaceId.uuidString]
            ))
        }
        return .success(surfaceId)
    }

    /// 64 KiB cap on the serialised payload accepted by v2 conversation
    /// push. Matches the metadata path. Defends the snapshot file against
    /// oversized hook input.
    nonisolated static let conversationPayloadMaxBytes: Int = 64 * 1024

    /// Bool detection for payload coercion. Swift `Bool` bridges to
    /// `NSNumber` on Apple platforms, so a naive `as? NSNumber` cast
    /// succeeds for booleans and silently coerces them to `.number(1.0)`.
    /// Use `CFBooleanGetTypeID` to disambiguate.
    nonisolated func conversationBoolValue(_ v: Any) -> Bool? {
        let cf = v as CFTypeRef
        if CFGetTypeID(cf) == CFBooleanGetTypeID() {
            return (v as? Bool)
        }
        return nil
    }

    /// Synchronous bridge into the `ConversationStore` actor. Each call
    /// hops onto a Task and waits via a semaphore so the v2 dispatch
    /// thread (off-main) gets a result before returning. The store is
    /// a Swift actor so internal state-transitions are isolated; we only
    /// need this bridge because v2 handlers are sync.
    ///
    /// Bounded timeout (2 s); the actor never blocks on I/O so a hang
    /// here would mean a deadlock somewhere unrelated.
    nonisolated func conversationStoreSync<T: Sendable>(
        _ body: @escaping @Sendable (ConversationStore) async -> T
    ) -> T? {
        // C11-24: `Task.detached` so the spawned task does not inherit
        // `@MainActor` isolation from `TerminalController` (declared
        // `@MainActor` at line 18). Without this, the task body cannot
        // run while main is blocked on `sema.wait`, the actor call
        // never completes, and every store read times out even when the
        // actor has data. Verified by
        // reproducer at `notes/c11-24-snapshot-capture-bug.md`.
        let store = ConversationStore.shared
        nonisolated(unsafe) var result: T?
        let sema = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            result = await body(store)
            sema.signal()
        }
        if sema.wait(timeout: .now() + 2.0) == .success {
            return result
        }
        return nil
    }







    func conversationRefAsDict(_ ref: ConversationRef) -> [String: Any] {
        return [
            "kind": ref.kind,
            "id": ref.id,
            "placeholder": ref.placeholder,
            "cwd": v2OrNull(ref.cwd),
            "captured_at": ref.capturedAt.timeIntervalSince1970,
            "captured_via": ref.capturedVia.rawValue,
            "state": ref.state.rawValue,
            "diagnostic_reason": v2OrNull(ref.diagnosticReason),
            // C11-586: the file recovery stats first, and the agent process
            // that reported this conversation.
            "transcript_path": v2OrNull(ref.transcriptPath),
            "agent_run": v2OrNull(ref.agentRun)
        ]
    }

    // MARK: - V2 Notification Methods









    // MARK: - V2 App Focus Methods



    // MARK: - V2 Browser Methods




    enum V2JavaScriptResult {
        case success(Any?)
        case failure(String)
    }












    func enqueueBrowserDialog(
        surfaceId: UUID,
        type: String,
        message: String,
        defaultText: String?,
        responder: @escaping (_ accept: Bool, _ text: String?) -> Void
    ) {
        var queue = v2BrowserDialogQueueBySurface[surfaceId] ?? []
        queue.append(V2BrowserPendingDialog(type: type, message: message, defaultText: defaultText, responder: responder))
        if queue.count > 16 {
            // Keep bounded memory while preserving FIFO semantics for newest entries.
            queue.removeFirst(queue.count - 16)
        }
        v2BrowserDialogQueueBySurface[surfaceId] = queue
    }



    func v2PNGData(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    nonisolated func bestEffortPruneTemporaryFiles(
        in directoryURL: URL,
        keepingMostRecent maxCount: Int = 50,
        maxAge: TimeInterval = 24 * 60 * 60
    ) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let now = Date()
        let datedEntries = entries.compactMap { url -> (url: URL, date: Date)? in
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .creationDateKey]),
                  values.isRegularFile == true else {
                return nil
            }
            return (url, values.contentModificationDate ?? values.creationDate ?? .distantPast)
        }.sorted { $0.date > $1.date }

        for (index, entry) in datedEntries.enumerated() {
            if index >= maxCount || now.timeIntervalSince(entry.date) > maxAge {
                try? FileManager.default.removeItem(at: entry.url)
            }
        }
    }

    // MARK: - Markdown


    // MARK: - M3 — structured sidebar.state


    /// Build the agent_chip payload for inclusion in `sidebar.state` (v2) and `sidebar_state` (v1 text).
    func resolveAgentChipDict(workspace ws: Workspace) -> [String: Any] {
        guard let focusedId = ws.focusedPanelId else {
            return ["present": false]
        }
        let (values, sources) = Self.canonicalMetadataSnapshot(workspaceId: ws.id, surfaceId: focusedId)
        guard let chip = AgentChipResolver.resolve(
            focusedSurfaceId: focusedId,
            metadata: values,
            sources: sources
        ) else {
            return ["present": false]
        }

        var out: [String: Any] = [
            "present": true,
            "terminal_type": chip.terminalType,
            "icon_asset": chip.iconAsset,
            "source_surface_id": chip.sourceSurfaceId.uuidString,
            "source_surface_ref": v2Ref(kind: .surface, uuid: chip.sourceSurfaceId)
        ]
        if let model = chip.model { out["model"] = model }
        // Raw id detected from the harness's own session files; `display_label`
        // is the friendly name (declared/explicit model wins over detection).
        if let detected = chip.detectedModel { out["model_detected"] = detected }
        if let modelLabel = chip.modelLabel { out["model_label"] = modelLabel }
        if let displayLabel = chip.displayLabel { out["display_label"] = displayLabel }
        if let source = chip.source { out["source"] = source }
        var perKey: [String: Any] = [:]
        if let tts = chip.terminalTypeSource { perKey["terminal_type"] = tts }
        if let ms = chip.modelSource { perKey["model"] = ms }
        out["per_key_sources"] = perKey
        return out
    }

    // MARK: - M3/M6 helpers

    /// Pair (metadata, per-key source enum) for consumers that only read the
    /// canonical subset. Parses the JSON-shaped sidecar returned by
    /// SurfaceMetadataStore into typed `MetadataSource` values.
    static func canonicalMetadataSnapshot(
        workspaceId: UUID,
        surfaceId: UUID
    ) -> (values: [String: Any], sources: [String: MetadataSource]) {
        let (values, rawSources) = PanelMetadataStore.shared.getMetadata(
            workspaceId: workspaceId, surfaceId: surfaceId
        )
        var sources: [String: MetadataSource] = [:]
        for (key, entry) in rawSources {
            if let name = entry["source"] as? String,
               let src = MetadataSource(rawValue: name) {
                sources[key] = src
            }
        }
        return (values, sources)
    }

    /// Resolve `(Workspace, surfaceId)` for markdown/sidebar code paths.
    func v2ResolveWorkspaceSurface(params: [String: Any]) -> (Workspace, UUID)? {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else { return nil }
        var out: (Workspace, UUID)?
        v2MainSync {
            if let surfaceId = v2UUID(params, "surface_id") {
                for ws in workspaceManager.workspaces where ws.panels[surfaceId] != nil {
                    out = (ws, surfaceId)
                    return
                }
                return
            }
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager),
                  let surfaceId = ws.focusedPanelId else { return }
            out = (ws, surfaceId)
        }
        return out
    }

    // MARK: - M6 — markdown.get_content


    // MARK: - Browser



































































































    private struct ReadScreenOptions {
        let surfaceArg: String
        let includeScrollback: Bool
        let lineLimit: Int?
    }

    private struct ReadScreenParseError: Error {
        let message: String
    }

    private func parseReadScreenArgs(_ args: String) -> Result<ReadScreenOptions, ReadScreenParseError> {
        let tokens = args
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        var surfaceArg: String?
        var includeScrollback = false
        var lineLimit: Int?
        var idx = 0

        while idx < tokens.count {
            let token = tokens[idx]
            switch token {
            case "--scrollback":
                includeScrollback = true
                idx += 1
            case "--lines":
                guard idx + 1 < tokens.count, let parsed = Int(tokens[idx + 1]), parsed > 0 else {
                    return .failure(ReadScreenParseError(message: "ERROR: --lines must be greater than 0"))
                }
                lineLimit = parsed
                includeScrollback = true
                idx += 2
            default:
                guard surfaceArg == nil else {
                    return .failure(ReadScreenParseError(message: "ERROR: Usage: read_screen [id|idx] [--scrollback] [--lines <n>]"))
                }
                surfaceArg = token
                idx += 1
            }
        }

        return .success(
            ReadScreenOptions(
                surfaceArg: surfaceArg ?? "",
                includeScrollback: includeScrollback,
                lineLimit: lineLimit
            )
        )
    }

    private func tailTerminalLines(_ text: String, maxLines: Int) -> String {
        guard maxLines > 0 else { return "" }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > maxLines else { return text }
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    private func readTerminalTextBase64(surfaceArg: String, includeScrollback: Bool = false, lineLimit: Int? = nil) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let trimmedSurfaceArg = surfaceArg.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = "ERROR: No tab selected"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                return
            }

            let panelId: UUID?
            if trimmedSurfaceArg.isEmpty {
                panelId = workspace.focusedPanelId
            } else {
                panelId = resolveSurfaceId(from: trimmedSurfaceArg, workspace: workspace)
            }

            guard let panelId,
                  let terminalPanel = workspace.terminalPanel(for: panelId) else {
                result = "ERROR: Terminal surface not found"
                return
            }

            result = readTerminalTextBase64(
                terminalPanel: terminalPanel,
                includeScrollback: includeScrollback,
                lineLimit: lineLimit
            )
        }
        return result
    }

    func readScreenText(_ args: String) -> String {
        let options: ReadScreenOptions
        switch parseReadScreenArgs(args) {
        case .success(let parsed):
            options = parsed
        case .failure(let error):
            return error.message
        }

        let response = readTerminalTextBase64(
            surfaceArg: options.surfaceArg,
            includeScrollback: options.includeScrollback,
            lineLimit: options.lineLimit
        )
        guard response.hasPrefix("OK ") else { return response }

        let payload = String(response.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        if payload.isEmpty {
            return ""
        }

        guard let data = Data(base64Encoded: payload) else {
            return "ERROR: Failed to decode terminal text"
        }
        return String(decoding: data, as: UTF8.self)
    }

    func helpText() -> String {
        var text = """
        Hierarchy: Workspace (sidebar entry) > Area (split region) > Tab (terminal/browser/markdown).

        Available commands:
          ping                        - Check if server is running
          list_workspaces             - List all workspaces with IDs
          new_workspace               - Create a new workspace
          select_workspace <id|index> - Select workspace by ID or index (0-based)
          current_workspace           - Get current workspace ID
          close_workspace <id>        - Close workspace by ID

        Split & tab commands:
          new_split <direction> [tab]   - Split tab (left/right/up/down)
          drag_surface_to_split <id|idx> <direction> - Move tab into a new split (drag-to-edge)
          new_pane [--type=terminal|browser] [--direction=left|right|up|down] [--url=...]
          new_surface [--type=terminal|browser] [--pane=<pane-id|index>] [--url=...]
          list_surfaces [workspace]       - List tabs for workspace (current if omitted)
          list_panes                      - List all areas with IDs
          list_pane_surfaces [--pane=<pane-id|index>] - List tabs in area
          focus_surface <id|idx>          - Focus tab by ID or index
          focus_pane <pane-id|index>      - Focus an area
          focus_surface_by_panel <tab_id> - Focus tab by tab ID
          close_surface [id|idx]          - Close tab (collapse split)
          reload_config [soft]            - Reload Ghostty config and refresh terminals
          refresh_surfaces                - Force refresh all terminals
          surface_health [workspace]      - Check view health of all tabs

        Input commands:
          send <text>                     - Send text to current terminal
          send_key <key>                  - Send special key. Vocabulary:
                                            enter/return, tab, escape, space, backspace, delete,
                                            up, down, left, right, home, end, pageup, pagedown,
                                            f1-f12, ctrl-c, ctrl-d, ctrl-z, ctrl-<letter>
          send_surface <id|idx> <text>    - Send text to a specific terminal
          send_key_surface <id|idx> <key> - Send special key to a specific terminal
          read_screen [id|idx] [--scrollback] [--lines N] - Read terminal text (plain text)

        Notification commands:
          notify <title>|<subtitle>|<body>   - Notify focused tab
          notify_surface <id|idx> <payload>  - Notify a specific tab
          notify_target <workspace_id> <surface_id> <payload> - Notify by workspace+tab
          notify_turn_end <workspace_id> <surface_id> <payload> - notify_target for an agent's turn end
          notify_needs_you <workspace_id> <surface_id> [ask=<session>/<request>] <payload> - notify_target for an agent stopped on the operator
          list_notifications              - List all notifications
          clear_notifications [--tab=X]    - Clear notifications (all or per-workspace; --tab=X is a workspace id)
          set_app_focus <active|inactive|clear> - Override app focus state
          simulate_app_active             - Trigger app active handler
          set_status <key> <value> [--icon=X] [--color=#hex] [--url=X] [--priority=N] [--format=plain|markdown] [--tab=X] - Set a status entry
          report_meta <key> <value> [--icon=X] [--color=#hex] [--url=X] [--priority=N] [--format=plain|markdown] [--tab=X] - Set sidebar metadata entry
          report_meta_block <key> [--priority=N] [--tab=X] -- <markdown> - Set freeform sidebar markdown block
          clear_status <key> [--tab=X] - Remove a status entry
          clear_meta <key> [--tab=X] - Remove sidebar metadata entry
          clear_meta_block <key> [--tab=X] - Remove sidebar markdown block
          list_status [--tab=X]   - List all status entries
          list_meta [--tab=X]     - List sidebar metadata entries
          list_meta_blocks [--tab=X] - List sidebar markdown blocks
          log [--level=X] [--source=X] [--tab=X] -- <message> - Append a log entry
          clear_log [--tab=X]     - Clear log entries
          list_log [--limit=N] [--tab=X] - List log entries
          set_progress <0.0-1.0> [--label=X] [--tab=X] - Set progress bar
          clear_progress [--tab=X] - Clear progress bar
          report_git_branch <branch> [--status=dirty] [--tab=X] [--panel=Y] - Report git branch
          clear_git_branch [--tab=X] [--panel=Y] - Clear git branch
          report_pr <number> <url> [--label=PR] [--state=open|merged|closed] [--branch=<name>] [--checks=pass|fail|pending] [--tab=X] [--panel=Y] - Report pull request / review item
          report_review <number> <url> [--label=MR] [--state=open|merged|closed] [--checks=pass|fail|pending] [--tab=X] [--panel=Y] - Alias for provider-specific review item
          clear_pr [--tab=X] [--panel=Y] - Clear pull request
          report_ports <port1> [port2...] [--tab=X] [--panel=Y] - Report listening ports
          report_tty <tty_name> [--tab=X] [--panel=Y] - Register TTY for batched port scanning
          ports_kick [--tab=X] [--panel=Y] - Request batched port scan for tab
          report_shell_state <prompt|running> [--tab=X] [--panel=Y] - Report whether the shell is idle at a prompt or running a command
          report_pwd <path> [--tab=X] [--panel=Y] - Report current working directory
          clear_ports [--tab=X] [--panel=Y] - Clear listening ports
          sidebar_state [--tab=X] - Dump sidebar metadata
          reset_sidebar [--tab=X] - Clear sidebar metadata

        Browser commands:
          open_browser [url]              - Create browser tab with optional URL
          navigate <tab_id> <url>       - Navigate browser to URL
          browser_back <tab_id>         - Go back in browser history
          browser_forward <tab_id>      - Go forward in browser history
          browser_reload <tab_id>       - Reload browser page
          get_url <tab_id>              - Get current URL of browser tab
          focus_webview <tab_id>        - Move keyboard focus into the WKWebView (for tests)
          is_webview_focused <tab_id>   - Return true/false if WKWebView is first responder

          help                            - Show this help
        """
#if DEBUG
        text += """

          focus_notification <workspace|idx> [surface|idx] - Focus via notification flow
          flash_count <id|idx>            - Read flash count for a panel
          reset_flash_counts              - Reset flash counters
          screenshot [label]              - Capture window screenshot
          set_shortcut <name> <combo|clear> - Set a keyboard shortcut (test-only)
          simulate_shortcut <combo>       - Simulate a keyDown shortcut (test-only)
          simulate_type <text>            - Insert text into the current first responder (test-only)
          simulate_file_drop <id|idx> <path[|path...]> - Simulate dropping file path(s) on terminal (test-only)
          seed_drag_pasteboard_fileurl    - Seed NSDrag pasteboard with public.file-url (test-only)
          seed_drag_pasteboard_tabtransfer - Seed NSDrag pasteboard with tab transfer type (test-only)
          seed_drag_pasteboard_sidebar_reorder - Seed NSDrag pasteboard with sidebar reorder type (test-only)
          seed_drag_pasteboard_types <types> - Seed NSDrag pasteboard with comma/space-separated types (fileurl, tabtransfer, sidebarreorder, or raw UTI)
          clear_drag_pasteboard           - Clear NSDrag pasteboard (test-only)
          drop_hit_test <x 0-1> <y 0-1> - Hit-test file-drop overlay at normalised coords (test-only)
          drag_hit_chain <x 0-1> <y 0-1> - Return hit-view chain at normalised coords (test-only)
          overlay_hit_gate <event|none> - Return true/false if file-drop overlay would capture hit-testing for event type (test-only)
          overlay_drop_gate [external|local] - Return true/false if file-drop overlay would capture drag destination routing (test-only)
          portal_hit_gate <event|none> - Return true/false if terminal portal should pass hit-testing to SwiftUI drag targets (test-only)
          sidebar_overlay_gate [active|inactive] - Return true/false if sidebar outside-drop overlay would capture (test-only)
          terminal_drop_overlay_probe [deferred|direct] - Trigger focused terminal drop-overlay show path and report animation counts (test-only)
          activate_app                    - Bring app + main window to front (test-only)
          send_workspace <workspace_id> <text> - Send text to a workspace's selected terminal (test-only)
          is_terminal_focused <id|idx>    - Return true/false if terminal surface is first responder (test-only)
          read_terminal_text [id|idx]     - Read visible terminal text (base64, test-only)
          render_stats [id|idx]           - Read terminal render stats (draw counters, test-only)
          layout_debug                    - Dump bonsplit layout + selected panel bounds (test-only)
          bonsplit_underflow_count        - Count bonsplit arranged-subview underflow events (test-only)
          reset_bonsplit_underflow_count  - Reset bonsplit underflow counter (test-only)
          empty_panel_count               - Count EmptyPanelView appearances (test-only)
          reset_empty_panel_count         - Reset EmptyPanelView appearance count (test-only)
        """
#endif
        return text
    }

#if DEBUG
    func setShortcut(_ args: String) -> String {
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            return "ERROR: Usage: set_shortcut <name> <combo|clear>"
        }

        let name = parts[0].lowercased()
        let combo = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)

        let defaultsKey: String?
        switch name {
        case "focus_left", "focusleft":
            defaultsKey = KeyboardShortcutSettings.focusLeftKey
        case "focus_right", "focusright":
            defaultsKey = KeyboardShortcutSettings.focusRightKey
        case "focus_up", "focusup":
            defaultsKey = KeyboardShortcutSettings.focusUpKey
        case "focus_down", "focusdown":
            defaultsKey = KeyboardShortcutSettings.focusDownKey
        default:
            defaultsKey = nil
        }

        guard let defaultsKey else {
            return "ERROR: Unknown shortcut name. Supported: focus_left, focus_right, focus_up, focus_down"
        }

        if combo.lowercased() == "clear" || combo.lowercased() == "default" || combo.lowercased() == "reset" {
            UserDefaults.standard.removeObject(forKey: defaultsKey)
            return "OK"
        }

        guard let parsed = parseShortcutCombo(combo) else {
            return "ERROR: Invalid combo. Example: cmd+ctrl+h"
        }

        let shortcut = StoredShortcut(
            key: parsed.storedKey,
            command: parsed.modifierFlags.contains(.command),
            shift: parsed.modifierFlags.contains(.shift),
            option: parsed.modifierFlags.contains(.option),
            control: parsed.modifierFlags.contains(.control)
        )
        guard let data = try? JSONEncoder().encode(shortcut) else {
            return "ERROR: Failed to encode shortcut"
        }
        UserDefaults.standard.set(data, forKey: defaultsKey)
        return "OK"
    }

    private func prepareWindowForSyntheticInput(_ window: NSWindow?) {
        guard !Self.shouldSuppressSocketCommandActivation() else { return }
        guard let window else { return }
        // Keep socket-driven input simulation focused on the intended window without
        // paying repeated activation/order-front costs for every synthetic key event.
        if !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
        }
        if !window.isKeyWindow || !window.isVisible {
            window.makeKeyAndOrderFront(nil)
        }
    }

    func simulateShortcut(_ args: String) -> String {
        let combo = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !combo.isEmpty else {
            return "ERROR: Usage: simulate_shortcut <combo>"
        }
        guard let parsed = parseShortcutCombo(combo) else {
            return "ERROR: Invalid combo. Example: cmd+ctrl+h"
        }

        // Stamp at socket-handler arrival so event.timestamp includes any wait
        // before the main-thread event dispatch.
        let requestTimestamp = ProcessInfo.processInfo.systemUptime

        var result = "ERROR: Failed to create event"
        v2MainSync {
            // Prefer the current active-tab-manager window so shortcut simulation stays
            // scoped to the intended window even when NSApp.keyWindow is stale.
            let targetWindow: NSWindow? = {
                if let activeWorkspaceManager = self.workspaceManager,
                   let windowId = AppDelegate.shared?.windowId(for: activeWorkspaceManager),
                   let window = AppDelegate.shared?.mainWindow(for: windowId) {
                    return window
                }
                return NSApp.keyWindow
                    ?? NSApp.mainWindow
                    ?? NSApp.windows.first(where: { $0.isVisible })
                    ?? NSApp.windows.first
            }()
            prepareWindowForSyntheticInput(targetWindow)
            let windowNumber = targetWindow?.windowNumber ?? 0
            guard let keyDownEvent = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: parsed.modifierFlags,
                timestamp: requestTimestamp,
                windowNumber: windowNumber,
                context: nil,
                characters: parsed.characters,
                charactersIgnoringModifiers: parsed.charactersIgnoringModifiers,
                isARepeat: false,
                keyCode: parsed.keyCode
            ) else {
                result = "ERROR: NSEvent.keyEvent returned nil"
                return
            }
            let keyUpEvent = NSEvent.keyEvent(
                with: .keyUp,
                location: .zero,
                modifierFlags: parsed.modifierFlags,
                timestamp: requestTimestamp + 0.0001,
                windowNumber: windowNumber,
                context: nil,
                characters: parsed.characters,
                charactersIgnoringModifiers: parsed.charactersIgnoringModifiers,
                isARepeat: false,
                keyCode: parsed.keyCode
            )
            // Socket-driven shortcut simulation should reuse the exact same matching logic as the
            // app-level shortcut monitor (so tests are hermetic), while still falling back to the
            // normal responder chain for plain typing.
            if let delegate = AppDelegate.shared, delegate.debugHandleCustomShortcut(event: keyDownEvent) {
                result = "OK"
                return
            }
            NSApp.sendEvent(keyDownEvent)
            if let keyUpEvent {
                NSApp.sendEvent(keyUpEvent)
            }
            result = "OK"
        }
        return result
    }

    func activateApp() -> String {
        v2MainSync {
            NSApp.activate(ignoringOtherApps: true)
            NSApp.unhide(nil)
            let hasMainTerminalWindow = NSApp.windows.contains { window in
                guard let raw = window.identifier?.rawValue else { return false }
                return raw == "cmux.main" || raw.hasPrefix("cmux.main.")
            }

            if !hasMainTerminalWindow {
                AppDelegate.shared?.openNewMainWindow(nil)
            }

            if let window = NSApp.mainWindow
                ?? NSApp.keyWindow
                ?? NSApp.windows.first(where: { win in
                    guard let raw = win.identifier?.rawValue else { return false }
                    return raw == "cmux.main" || raw.hasPrefix("cmux.main.")
                })
                ?? NSApp.windows.first {
                window.makeKeyAndOrderFront(nil)
            }
        }
        return "OK"
    }

    func simulateType(_ args: String) -> String {
        let raw = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return "ERROR: Usage: simulate_type <text>"
        }

        // Socket commands are line-based; allow callers to express control chars with backslash escapes.
        let text = unescapeSocketText(raw)

        var result = "ERROR: No window"
        v2MainSync {
            // Like simulate_shortcut, prefer a visible window so debug automation doesn't
            // fail during key window transitions.
            guard let window = NSApp.keyWindow
                ?? NSApp.mainWindow
                ?? NSApp.windows.first(where: { $0.isVisible })
                ?? NSApp.windows.first else { return }
            prepareWindowForSyntheticInput(window)
            guard let fr = window.firstResponder else {
                result = "ERROR: No first responder"
                return
            }

            if let client = fr as? NSTextInputClient {
                client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                result = "OK"
                return
            }

            // Fall back to the responder chain insertText action.
            (fr as? NSResponder)?.insertText(text)
            result = "OK"
        }
        return result
    }

    func simulateFileDrop(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let parts = args.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            return "ERROR: Usage: simulate_file_drop <id|idx> <path[|path...]>"
        }

        let target = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPaths = parts[1]
        let paths = rawPaths
            .split(separator: "|")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !paths.isEmpty else {
            return "ERROR: Usage: simulate_file_drop <id|idx> <path[|path...]>"
        }

        var result = "ERROR: Surface not found"
        v2MainSync {
            guard let panel = resolveTerminalPanel(from: target, workspaceManager: workspaceManager) else { return }
            result = panel.hostedView.debugSimulateFileDrop(paths: paths)
                ? "OK"
                : "ERROR: Failed to simulate drop"
        }
        return result
    }

    func seedDragPasteboardFileURL() -> String {
        return seedDragPasteboardTypes("fileurl")
    }

    func seedDragPasteboardPanelTransfer() -> String {
        return seedDragPasteboardTypes("tabtransfer")
    }

    func seedDragPasteboardSidebarReorder() -> String {
        return seedDragPasteboardTypes("sidebarreorder")
    }

    func seedDragPasteboardTypes(_ args: String) -> String {
        let raw = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            return "ERROR: Usage: seed_drag_pasteboard_types <type[,type...]>"
        }

        let tokens = raw
            .split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else {
            return "ERROR: Usage: seed_drag_pasteboard_types <type[,type...]>"
        }

        var types: [NSPasteboard.PasteboardType] = []
        for token in tokens {
            guard let mapped = dragPasteboardType(from: token) else {
                return "ERROR: Unknown drag type '\(token)'"
            }
            if !types.contains(mapped) {
                types.append(mapped)
            }
        }

        v2MainSync {
            _ = NSPasteboard(name: .drag).declareTypes(types, owner: nil)
        }
        return "OK"
    }

    func clearDragPasteboard() -> String {
        v2MainSync {
            _ = NSPasteboard(name: .drag).clearContents()
        }
        return "OK"
    }

    func overlayHitGate(_ args: String) -> String {
        let token = args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !token.isEmpty else {
            return "ERROR: Usage: overlay_hit_gate <leftMouseDragged|rightMouseDragged|otherMouseDragged|mouseMoved|mouseEntered|mouseExited|flagsChanged|cursorUpdate|appKitDefined|systemDefined|applicationDefined|periodic|leftMouseDown|leftMouseUp|rightMouseDown|rightMouseUp|otherMouseDown|otherMouseUp|scrollWheel|none>"
        }

        let parsedEvent = parseOverlayEventType(token)
        guard parsedEvent.isKnown else {
            return "ERROR: Unknown event type '\(args.trimmingCharacters(in: .whitespacesAndNewlines))'"
        }
        let eventType = parsedEvent.eventType

        var shouldCapture = false
        v2MainSync {
            let pb = NSPasteboard(name: .drag)
            shouldCapture = DragOverlayRoutingPolicy.shouldCaptureFileDropOverlay(
                pasteboardTypes: pb.types,
                eventType: eventType
            )
        }

        return shouldCapture ? "true" : "false"
    }

    func overlayDropGate(_ args: String) -> String {
        let token = args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasLocalDraggingSource: Bool
        switch token {
        case "", "external":
            hasLocalDraggingSource = false
        case "local":
            hasLocalDraggingSource = true
        default:
            return "ERROR: Usage: overlay_drop_gate [external|local]"
        }

        var shouldCapture = false
        v2MainSync {
            let pb = NSPasteboard(name: .drag)
            shouldCapture = DragOverlayRoutingPolicy.shouldCaptureFileDropDestination(
                pasteboardTypes: pb.types,
                hasLocalDraggingSource: hasLocalDraggingSource
            )
        }
        return shouldCapture ? "true" : "false"
    }

    func portalHitGate(_ args: String) -> String {
        let token = args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !token.isEmpty else {
            return "ERROR: Usage: portal_hit_gate <leftMouseDragged|rightMouseDragged|otherMouseDragged|mouseMoved|mouseEntered|mouseExited|flagsChanged|cursorUpdate|appKitDefined|systemDefined|applicationDefined|periodic|leftMouseDown|leftMouseUp|rightMouseDown|rightMouseUp|otherMouseDown|otherMouseUp|scrollWheel|none>"
        }
        let parsedEvent = parseOverlayEventType(token)
        guard parsedEvent.isKnown else {
            return "ERROR: Unknown event type '\(args.trimmingCharacters(in: .whitespacesAndNewlines))'"
        }
        let eventType = parsedEvent.eventType

        var shouldPassThrough = false
        v2MainSync {
            let pb = NSPasteboard(name: .drag)
            shouldPassThrough = DragOverlayRoutingPolicy.shouldPassThroughPortalHitTesting(
                pasteboardTypes: pb.types,
                eventType: eventType
            )
        }
        return shouldPassThrough ? "true" : "false"
    }

    func sidebarOverlayGate(_ args: String) -> String {
        let token = args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasSidebarDragState: Bool
        switch token {
        case "", "active":
            hasSidebarDragState = true
        case "inactive":
            hasSidebarDragState = false
        default:
            return "ERROR: Usage: sidebar_overlay_gate [active|inactive]"
        }

        var shouldCapture = false
        v2MainSync {
            let pb = NSPasteboard(name: .drag)
            shouldCapture = DragOverlayRoutingPolicy.shouldCaptureSidebarExternalOverlay(
                hasSidebarDragState: hasSidebarDragState,
                pasteboardTypes: pb.types
            )
        }
        return shouldCapture ? "true" : "false"
    }

    func terminalDropOverlayProbe(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let token = args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let useDeferredPath: Bool
        switch token {
        case "", "deferred":
            useDeferredPath = true
        case "direct":
            useDeferredPath = false
        default:
            return "ERROR: Usage: terminal_drop_overlay_probe [deferred|direct]"
        }

        var result = "ERROR: No selected workspace"
        v2MainSync {
            guard let selectedId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == selectedId }) else {
                return
            }

            let terminalPanel = workspace.focusedTerminalPanel
                ?? orderedPanels(in: workspace).compactMap { $0 as? TerminalPanel }.first
            guard let terminalPanel else {
                result = "ERROR: No terminal panel available"
                return
            }

            let probe = terminalPanel.hostedView.debugProbeDropOverlayAnimation(
                useDeferredPath: useDeferredPath
            )
            let animated = probe.after > probe.before
            let mode = useDeferredPath ? "deferred" : "direct"
            result = String(
                format: "OK mode=%@ animated=%d before=%d after=%d bounds=%.1fx%.1f",
                mode,
                animated ? 1 : 0,
                probe.before,
                probe.after,
                probe.bounds.width,
                probe.bounds.height
            )
        }
        return result
    }

    private func parseOverlayEventType(_ token: String) -> (isKnown: Bool, eventType: NSEvent.EventType?) {
        switch token {
        case "leftmousedragged":
            return (true, .leftMouseDragged)
        case "rightmousedragged":
            return (true, .rightMouseDragged)
        case "othermousedragged":
            return (true, .otherMouseDragged)
        case "mousemove", "mousemoved":
            return (true, .mouseMoved)
        case "mouseentered":
            return (true, .mouseEntered)
        case "mouseexited":
            return (true, .mouseExited)
        case "flagschanged":
            return (true, .flagsChanged)
        case "cursorupdate":
            return (true, .cursorUpdate)
        case "appkitdefined":
            return (true, .appKitDefined)
        case "systemdefined":
            return (true, .systemDefined)
        case "applicationdefined":
            return (true, .applicationDefined)
        case "periodic":
            return (true, .periodic)
        case "leftmousedown":
            return (true, .leftMouseDown)
        case "leftmouseup":
            return (true, .leftMouseUp)
        case "rightmousedown":
            return (true, .rightMouseDown)
        case "rightmouseup":
            return (true, .rightMouseUp)
        case "othermousedown":
            return (true, .otherMouseDown)
        case "othermouseup":
            return (true, .otherMouseUp)
        case "scrollwheel":
            return (true, .scrollWheel)
        case "none":
            return (true, nil)
        default:
            return (false, nil)
        }
    }

    private func dragPasteboardType(from token: String) -> NSPasteboard.PasteboardType? {
        let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "fileurl", "file-url", "public.file-url":
            return .fileURL
        case "tabtransfer", "tab-transfer", BonsplitDragTypes.tabTransferIdentifier:
            return DragOverlayRoutingPolicy.bonsplitTabTransferType
        case "sidebarreorder", "sidebar-reorder", "sidebar_tab_reorder",
            "com.stage11.c11.sidebar-tab-reorder":
            return DragOverlayRoutingPolicy.sidebarWorkspaceReorderType
        default:
            // Allow explicit UTI strings for ad-hoc debug probes.
            guard token.contains(".") else { return nil }
            return NSPasteboard.PasteboardType(token)
        }
    }

    /// Hit-tests the file-drop overlay's coordinate-to-terminal mapping.
    /// Takes normalised (0-1) x,y within the content area where (0,0) is the
    /// top-left corner and (1,1) is the bottom-right corner.  Returns the
    /// surface UUID of the terminal under that point, or "none".
    func dropHitTest(_ args: String) -> String {
        let parts = args.split(separator: " ").map(String.init)
        guard parts.count == 2,
              let nx = Double(parts[0]), let ny = Double(parts[1]),
              (0...1).contains(nx), (0...1).contains(ny) else {
            return "ERROR: Usage: drop_hit_test <x 0-1> <y 0-1>"
        }

        var result = "ERROR: No window"
        v2MainSync {
            guard let window = NSApp.mainWindow
                ?? NSApp.keyWindow
                ?? NSApp.windows.first(where: { win in
                    guard let raw = win.identifier?.rawValue else { return false }
                    return raw == "cmux.main" || raw.hasPrefix("cmux.main.")
                }),
                  let contentView = window.contentView,
                  let themeFrame = contentView.superview else { return }

            // Convert normalized top-left coordinates into a window point.
            let pointInTheme = NSPoint(
                x: contentView.frame.minX + (contentView.bounds.width * nx),
                y: contentView.frame.maxY - (contentView.bounds.height * ny)
            )
            let windowPoint = themeFrame.convert(pointInTheme, to: nil)

            if let overlay = objc_getAssociatedObject(window, &fileDropOverlayKey) as? FileDropOverlayView,
               let terminal = overlay.terminalUnderPoint(windowPoint),
               let surfaceId = terminal.terminalSurface?.id {
                result = surfaceId.uuidString.uppercased()
                return
            }

            result = "none"
        }
        return result
    }

    /// Return the hit-test chain at normalized (0-1) coordinates in the main window's
    /// content area. Used by regression tests to detect root-level drag destinations
    /// shadowing pane-local Bonsplit drop targets.
    func dragHitChain(_ args: String) -> String {
        let parts = args.split(separator: " ").map(String.init)
        guard parts.count == 2,
              let nx = Double(parts[0]), let ny = Double(parts[1]),
              (0...1).contains(nx), (0...1).contains(ny) else {
            return "ERROR: Usage: drag_hit_chain <x 0-1> <y 0-1>"
        }

        var result = "ERROR: No window"
        v2MainSync {
            guard let window = NSApp.mainWindow
                ?? NSApp.keyWindow
                ?? NSApp.windows.first(where: { win in
                    guard let raw = win.identifier?.rawValue else { return false }
                    return raw == "cmux.main" || raw.hasPrefix("cmux.main.")
                }),
                  let contentView = window.contentView,
                  let themeFrame = contentView.superview else { return }

            let pointInTheme = NSPoint(
                x: contentView.frame.minX + (contentView.bounds.width * nx),
                y: contentView.frame.maxY - (contentView.bounds.height * ny)
            )

            let overlay = objc_getAssociatedObject(window, &fileDropOverlayKey) as? NSView
            if let overlay { overlay.isHidden = true }
            defer { overlay?.isHidden = false }

            guard let hit = themeFrame.hitTest(pointInTheme) else {
                result = "none"
                return
            }

            var chain: [String] = []
            var current: NSView? = hit
            var depth = 0
            while let view = current, depth < 8 {
                chain.append(debugDragHitViewDescriptor(view))
                current = view.superview
                depth += 1
            }
            result = chain.joined(separator: "->")
        }
        return result
    }

    private func debugDragHitViewDescriptor(_ view: NSView) -> String {
        let className = String(describing: type(of: view))
        let pointer = String(describing: Unmanaged.passUnretained(view).toOpaque())
        let types = view.registeredDraggedTypes
        let renderedTypes: String
        if types.isEmpty {
            renderedTypes = "-"
        } else {
            let raw = types.map(\.rawValue)
            renderedTypes = raw.count <= 4
                ? raw.joined(separator: ",")
                : raw.prefix(4).joined(separator: ",") + ",+\(raw.count - 4)"
        }
        return "\(className)@\(pointer){dragTypes=\(renderedTypes)}"
    }

    private func unescapeSocketText(_ input: String) -> String {
        var out = ""
        var escaping = false
        for ch in input {
            if escaping {
                switch ch {
                case "n":
                    out.append("\n")
                case "r":
                    out.append("\r")
                case "t":
                    out.append("\t")
                case "\\":
                    out.append("\\")
                default:
                    out.append("\\")
                    out.append(ch)
                }
                escaping = false
            } else if ch == "\\" {
                escaping = true
            } else {
                out.append(ch)
            }
        }
        if escaping {
            out.append("\\")
        }
        return out
    }

    private static func responderChainContains(_ start: NSResponder?, target: NSResponder) -> Bool {
        var r = start
        var hops = 0
        while let cur = r, hops < 64 {
            if cur === target { return true }
            r = cur.nextResponder
            hops += 1
        }
        return false
    }

    func isTerminalFocused(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let panelArg = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !panelArg.isEmpty else { return "ERROR: Usage: is_terminal_focused <panel_id|idx>" }

        var result = "false"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                result = "false"
                return
            }

            guard let panelId = resolveSurfaceId(from: panelArg, workspace: workspace),
                  let terminalPanel = workspace.terminalPanel(for: panelId) else {
                result = "false"
                return
            }
            result = terminalPanel.hostedView.isSurfaceViewFirstResponder() ? "true" : "false"
        }
        return result
    }

    func readTerminalText(_ args: String) -> String {
        readTerminalTextBase64(surfaceArg: args)
    }

    private struct RenderStatsResponse: Codable {
        let tickScheduling: GhosttyCallbackCoalescer<Void>.Stats
        let scrollbarScheduling: GhosttyCallbackCoalescer<GhosttyScrollbar>.Stats?
        let panelId: String
        let drawCount: Int
        let lastDrawTime: Double
        let metalDrawableCount: Int
        let metalLastDrawableTime: Double
        let presentCount: Int
        let lastPresentTime: Double
        let layerClass: String
        let layerContentsKey: String
        let inWindow: Bool
        let windowIsKey: Bool
        let windowOcclusionVisible: Bool
        let appIsActive: Bool
        let isActive: Bool
        let desiredFocus: Bool
        let isFirstResponder: Bool
    }

    func renderStats(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let panelArg = args.trimmingCharacters(in: .whitespacesAndNewlines)

        var result = "ERROR: No tab selected"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                return
            }

            let panelId: UUID?
            if panelArg.isEmpty {
                panelId = workspace.focusedPanelId
            } else {
                panelId = resolveSurfaceId(from: panelArg, workspace: workspace)
            }

            guard let panelId,
                  let terminalPanel = workspace.terminalPanel(for: panelId) else {
                result = "ERROR: Terminal surface not found"
                return
            }

            let stats = terminalPanel.hostedView.debugRenderStats()
            let payload = RenderStatsResponse(
                tickScheduling: GhosttyApp.shared.debugTickSchedulingStats(),
                scrollbarScheduling: terminalPanel.surface.debugCallbackContext?.scrollbarUpdates.debugStats(),
                panelId: panelId.uuidString,
                drawCount: stats.drawCount,
                lastDrawTime: stats.lastDrawTime,
                metalDrawableCount: stats.metalDrawableCount,
                metalLastDrawableTime: stats.metalLastDrawableTime,
                presentCount: stats.presentCount,
                lastPresentTime: stats.lastPresentTime,
                layerClass: stats.layerClass,
                layerContentsKey: stats.layerContentsKey,
                inWindow: stats.inWindow,
                windowIsKey: stats.windowIsKey,
                windowOcclusionVisible: stats.windowOcclusionVisible,
                appIsActive: stats.appIsActive,
                isActive: stats.isActive,
                desiredFocus: stats.desiredFocus,
                isFirstResponder: stats.isFirstResponder
            )

            let encoder = JSONEncoder()
            guard let data = try? encoder.encode(payload),
                  let json = String(data: data, encoding: .utf8) else {
                result = "ERROR: Failed to encode render_stats"
                return
            }

            result = "OK \(json)"
        }

        return result
    }

    private struct ParsedShortcutCombo {
        let storedKey: String
        let keyCode: UInt16
        let modifierFlags: NSEvent.ModifierFlags
        let characters: String
        let charactersIgnoringModifiers: String
    }

    private func parseShortcutCombo(_ combo: String) -> ParsedShortcutCombo? {
        let raw = combo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }

        let parts = raw
            .split(separator: "+")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }

        var flags: NSEvent.ModifierFlags = []
        var keyToken: String?

        for part in parts {
            let lower = part.lowercased()
            switch lower {
            case "cmd", "command", "super":
                flags.insert(.command)
            case "ctrl", "control":
                flags.insert(.control)
            case "opt", "option", "alt":
                flags.insert(.option)
            case "shift":
                flags.insert(.shift)
            default:
                // Treat as the key component.
                if keyToken == nil {
                    keyToken = part
                } else {
                    // Multiple non-modifier tokens is ambiguous.
                    return nil
                }
            }
        }

        guard var keyToken else { return nil }
        keyToken = keyToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyToken.isEmpty else { return nil }

        // Normalize a few named keys.
        let storedKey: String
        let keyCode: UInt16
        let charactersIgnoringModifiers: String

        switch keyToken.lowercased() {
        case "left":
            storedKey = "←"
            keyCode = 123
            charactersIgnoringModifiers = storedKey
        case "right":
            storedKey = "→"
            keyCode = 124
            charactersIgnoringModifiers = storedKey
        case "down":
            storedKey = "↓"
            keyCode = 125
            charactersIgnoringModifiers = storedKey
        case "up":
            storedKey = "↑"
            keyCode = 126
            charactersIgnoringModifiers = storedKey
        case "enter", "return":
            storedKey = "\r"
            keyCode = UInt16(kVK_Return)
            charactersIgnoringModifiers = storedKey
        default:
            let key = keyToken.lowercased()
            guard let code = keyCodeForShortcutKey(key) else { return nil }
            storedKey = key
            keyCode = code

            // Replicate a common system behavior: Ctrl+letter yields a control character in
            // charactersIgnoringModifiers (e.g. Ctrl+H => backspace). This is important for
            // testing keyCode fallback matching.
            if flags.contains(.control),
               key.count == 1,
               let scalar = key.unicodeScalars.first,
               scalar.isASCII,
               scalar.value >= 97, scalar.value <= 122 { // a-z
                let upper = scalar.value - 32
                let controlValue = upper - 64 // 'A' => 1
                charactersIgnoringModifiers = String(UnicodeScalar(controlValue)!)
            } else {
                charactersIgnoringModifiers = storedKey
            }
        }

        // For our shortcut matcher, characters aren't important beyond exercising edge cases.
        let chars = charactersIgnoringModifiers

        return ParsedShortcutCombo(
            storedKey: storedKey,
            keyCode: keyCode,
            modifierFlags: flags,
            characters: chars,
            charactersIgnoringModifiers: charactersIgnoringModifiers
        )
    }

    private func keyCodeForShortcutKey(_ key: String) -> UInt16? {
        // Matches macOS ANSI key codes for common printable keys and a few named specials.
        switch key {
        case "a": return 0   // kVK_ANSI_A
        case "s": return 1   // kVK_ANSI_S
        case "d": return 2   // kVK_ANSI_D
        case "f": return 3   // kVK_ANSI_F
        case "h": return 4   // kVK_ANSI_H
        case "g": return 5   // kVK_ANSI_G
        case "z": return 6   // kVK_ANSI_Z
        case "x": return 7   // kVK_ANSI_X
        case "c": return 8   // kVK_ANSI_C
        case "v": return 9   // kVK_ANSI_V
        case "b": return 11  // kVK_ANSI_B
        case "q": return 12  // kVK_ANSI_Q
        case "w": return 13  // kVK_ANSI_W
        case "e": return 14  // kVK_ANSI_E
        case "r": return 15  // kVK_ANSI_R
        case "y": return 16  // kVK_ANSI_Y
        case "t": return 17  // kVK_ANSI_T
        case "1": return 18  // kVK_ANSI_1
        case "2": return 19  // kVK_ANSI_2
        case "3": return 20  // kVK_ANSI_3
        case "4": return 21  // kVK_ANSI_4
        case "6": return 22  // kVK_ANSI_6
        case "5": return 23  // kVK_ANSI_5
        case "=": return 24  // kVK_ANSI_Equal
        case "9": return 25  // kVK_ANSI_9
        case "7": return 26  // kVK_ANSI_7
        case "-": return 27  // kVK_ANSI_Minus
        case "8": return 28  // kVK_ANSI_8
        case "0": return 29  // kVK_ANSI_0
        case "]": return 30  // kVK_ANSI_RightBracket
        case "o": return 31  // kVK_ANSI_O
        case "u": return 32  // kVK_ANSI_U
        case "[": return 33  // kVK_ANSI_LeftBracket
        case "i": return 34  // kVK_ANSI_I
        case "p": return 35  // kVK_ANSI_P
        case "l": return 37  // kVK_ANSI_L
        case "j": return 38  // kVK_ANSI_J
        case "'": return 39  // kVK_ANSI_Quote
        case "k": return 40  // kVK_ANSI_K
        case ";": return 41  // kVK_ANSI_Semicolon
        case "\\": return 42 // kVK_ANSI_Backslash
        case ",": return 43  // kVK_ANSI_Comma
        case "/": return 44  // kVK_ANSI_Slash
        case "n": return 45  // kVK_ANSI_N
        case "m": return 46  // kVK_ANSI_M
        case ".": return 47  // kVK_ANSI_Period
        case "`": return 50  // kVK_ANSI_Grave
        default:
            return nil
        }
    }
#endif

    #if !DEBUG
    private static func responderChainContains(_ start: NSResponder?, target: NSResponder) -> Bool {
        var responder = start
        var hops = 0
        while let current = responder, hops < 64 {
            if current === target { return true }
            responder = current.nextResponder
            hops += 1
        }
        return false
    }
    #endif

    func listWindows() -> String {
        let summaries = v2MainSync { AppDelegate.shared?.listMainWindowSummaries() } ?? []
        guard !summaries.isEmpty else { return "No windows" }

        let lines = summaries.enumerated().map { idx, item in
            let selected = item.isKeyWindow ? "*" : " "
            let selectedWs = item.selectedWorkspaceId?.uuidString ?? "none"
            return "\(selected) \(idx): \(item.windowId.uuidString) selected_workspace=\(selectedWs) workspaces=\(item.workspaceCount)"
        }
        return lines.joined(separator: "\n")
    }

    func currentWindow() -> String {
        guard let workspaceManager else { return "ERROR: TabManager not available" }
        guard let windowId = v2ResolveWindowId(workspaceManager: workspaceManager) else { return "ERROR: No active window" }
        return windowId.uuidString
    }

    func focusWindow(_ arg: String) -> String {
        let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let windowId = UUID(uuidString: trimmed) else { return "ERROR: Invalid window id" }

        let ok = v2MainSync { AppDelegate.shared?.focusMainWindow(windowId: windowId) ?? false }
        guard ok else { return "ERROR: Window not found" }

        if let tm = v2MainSync({ AppDelegate.shared?.workspaceManagerFor(windowId: windowId) }) {
            setActiveWorkspaceManager(tm)
        }
        return "OK"
    }

    func newWindow() -> String {
        guard let windowId = v2MainSync({ AppDelegate.shared?.createMainWindow() }) else {
            return "ERROR: Failed to create window"
        }
        if let tm = v2MainSync({ AppDelegate.shared?.workspaceManagerFor(windowId: windowId) }) {
            setActiveWorkspaceManager(tm)
        }
        return "OK \(windowId.uuidString)"
    }

    func closeWindow(_ arg: String) -> String {
        let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let windowId = UUID(uuidString: trimmed) else { return "ERROR: Invalid window id" }
        var held = false
        let result = v2MainSync {
            held = heldPageRefusal(closingWindow: windowId) != nil
            return held ? .invalidState : AppDelegate.shared?.closeMainWindow(windowId: windowId) ?? .notFound
        }
        if held { return "ERROR: " + OperatorOnlyHold.refusalMessage }
        switch result {
        case .closed:
            return "OK"
        case .invalidState:
            return "ERROR: invalid_state: Window has an attached sheet"
        case .notFound:
            return "ERROR: Window not found"
        }
    }

    func moveWorkspaceToWindow(_ args: String) -> String {
        let parts = args.split(separator: " ").map(String.init)
        guard parts.count >= 2 else { return "ERROR: Usage move_workspace_to_window <workspace_id> <window_id>" }
        guard let wsId = UUID(uuidString: parts[0]) else { return "ERROR: Invalid workspace id" }
        guard let windowId = UUID(uuidString: parts[1]) else { return "ERROR: Invalid window id" }

        var ok = false
        let focus = socketCommandAllowsInAppFocusMutations()
        v2MainSync {
            guard let srcTM = AppDelegate.shared?.workspaceManagerFor(workspaceId: wsId),
                  let dstTM = AppDelegate.shared?.workspaceManagerFor(windowId: windowId),
                  let ws = srcTM.detachWorkspace(workspaceId: wsId) else {
                ok = false
                return
            }
            dstTM.attachWorkspace(ws, select: focus)
            if focus {
                _ = AppDelegate.shared?.focusMainWindow(windowId: windowId)
                setActiveWorkspaceManager(dstTM)
            }
            ok = true
        }

        return ok ? "OK" : "ERROR: Move failed"
    }

    func listWorkspaces() -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        var result: String = ""
        v2MainSync {
            let workspaces = workspaceManager.workspaces.enumerated().map { (index, workspace) in
                let selected = workspace.id == workspaceManager.selectedWorkspaceId ? "*" : " "
                return "\(selected) \(index): \(workspace.id.uuidString) \(workspace.title)"
            }
            result = workspaces.joined(separator: "\n")
        }
        return result.isEmpty ? "No workspaces" : result
    }

    func newWorkspace() -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        var newWorkspaceId: UUID?
        let focus = socketCommandAllowsInAppFocusMutations()
        let creatorPanelId = SocketCommandContext.current?.callerPanelId
        guard v2MainSyncWithDeadline({
            let workspace = PanelLineage.shared.withCreator(creatorPanelId) {
                workspaceManager.addTab(select: focus, eagerLoadTerminal: !focus)
            }
            newWorkspaceId = workspace.id
            return
        }) != nil else {
            return "ERROR: main thread did not respond within deadline"
        }
        return "OK \(newWorkspaceId?.uuidString ?? "unknown")"
    }

    func newSplit(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        guard !parts.isEmpty else {
            return "ERROR: Invalid direction. Use left, right, up, or down."
        }

        let directionArg = parts[0]
        let panelArg = parts.count > 1 ? parts[1] : ""

        guard let direction = parseSplitDirection(directionArg) else {
            return "ERROR: Invalid direction. Use left, right, up, or down."
        }

        var result = "ERROR: Failed to create split"
        let creatorPanelId = SocketCommandContext.current?.callerPanelId
        guard v2MainSyncWithDeadline({
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                return
            }

            // If panel arg provided, resolve it; otherwise use focused panel
            let surfaceId: UUID?
            if !panelArg.isEmpty {
                surfaceId = self.resolveSurfaceId(from: panelArg, workspace: workspace)
                if surfaceId == nil {
                    result = "ERROR: Panel not found"
                    return
                }
            } else {
                surfaceId = workspace.focusedPanelId
            }

            guard let targetSurface = surfaceId else {
                result = "ERROR: No surface to split"
                return
            }

            if let newPanelId = PanelLineage.shared.withCreator(creatorPanelId, operation: {
                workspaceManager.newSplit(workspaceId: workspaceId, surfaceId: targetSurface, direction: direction)
            }) {
                result = "OK \(newPanelId.uuidString)"
            }
        }) != nil else {
            return "ERROR: main thread did not respond within deadline"
        }
        return result
    }

    func listSurfaces(_ workspaceArg: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }
        var result = ""
        v2MainSync {
            guard let workspace = resolveWorkspace(from: workspaceArg, workspaceManager: workspaceManager) else {
                result = "ERROR: Tab not found"
                return
            }
            let panels = orderedPanels(in: workspace)
            let focusedId = workspace.focusedPanelId
            let lines = panels.enumerated().map { index, panel in
                let selected = panel.id == focusedId ? "*" : " "
                return "\(selected) \(index): \(panel.id.uuidString)"
            }
            result = lines.isEmpty ? "No surfaces" : lines.joined(separator: "\n")
        }
        return result
    }

    func focusSurface(_ arg: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }
        let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ERROR: Missing panel id or index" }

        var success = false
        v2MainSync {
            let target = UUID(uuidString: trimmed).flatMap { id in
                AppDelegate.shared?.locateSurface(surfaceId: id).flatMap { location in
                    location.workspaceManager.workspaces.first { $0.id == location.workspaceId }
                }
            } ?? workspaceManager.selectedWorkspace
            guard let workspace = target else {
                return
            }

            if let uuid = UUID(uuidString: trimmed),
               workspace.panels[uuid] != nil {
                guard workspace.bonsplitTabIdFromTabId(uuid) != nil else { return }
                (workspace.owningWorkspaceManager ?? workspaceManager).focusSurface(workspaceId: workspace.id, surfaceId: uuid)
                success = true
                return
            }

            if let index = Int(trimmed), index >= 0 {
                let panels = orderedPanels(in: workspace)
                guard index < panels.count else { return }
                guard workspace.bonsplitTabIdFromTabId(panels[index].id) != nil else { return }
                (workspace.owningWorkspaceManager ?? workspaceManager).focusSurface(workspaceId: workspace.id, surfaceId: panels[index].id)
                success = true
            }
        }

        return success ? "OK" : "ERROR: Panel not found"
    }

    func notifyCurrent(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        var result = "OK"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId else {
                result = "ERROR: No tab selected"
                return
            }
            let surfaceId = workspaceManager.focusedSurfaceId(for: workspaceId)
            let (title, subtitle, body) = parseNotificationPayload(args)
            TerminalNotificationStore.shared.addNotification(
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                title: title,
                subtitle: subtitle,
                body: body
            )
        }
        return result
    }

    func notifySurface(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ERROR: Missing surface id or index" }

        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        let surfaceArg = parts[0]
        let payload = parts.count > 1 ? parts[1] : ""

        var result = "OK"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                result = "ERROR: No tab selected"
                return
            }
            guard let surfaceId = resolveSurfaceId(from: surfaceArg, workspace: workspace) else {
                result = "ERROR: Surface not found"
                return
            }
            let (title, subtitle, body) = parseNotificationPayload(payload)
            TerminalNotificationStore.shared.addNotification(
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                title: title,
                subtitle: subtitle,
                body: body
            )
        }
        return result
    }

    /// C11-499: the workspace a panel-scoped report means. A hook from a panel
    /// that moved after its shell started still names the workspace it started
    /// in; the panel is the identity, so follow it to the workspace it is in now.
    func workspaceFollowingPanel(_ panelId: UUID?, named workspace: Workspace?) -> Workspace? {
        guard let panelId, workspace?.panels[panelId] == nil,
              let located = AppDelegate.shared?.workspaceContainingPanel(
                  panelId: panelId,
                  preferredWorkspaceId: workspace?.id
              ) else { return workspace }
        return located.workspace
    }

    /// `notify_turn_end` is `notify_target` sent by the bundled Claude Stop
    /// hook: the notification is tagged as a turn end for the waiting check
    /// (C11H-261). An older CLI sends `notify_target`, which is never judged.
    func notifyTarget(_ args: String, origin: TerminalNotificationOrigin = .other) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ERROR: Usage: notify_target <workspace_id> <surface_id> <title>|<subtitle>|<body>" }

        let parts = trimmed.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return "ERROR: Usage: notify_target <workspace_id> <surface_id> <title>|<subtitle>|<body>" }

        let workspaceArg = parts[0]
        let panelArg = parts[1]
        let payload = parts.count > 2 ? parts[2] : ""

        var result = "OK"
        v2MainSync {
            let named: Workspace?
            if let workspaceId = UUID(uuidString: workspaceArg) {
                named = workspaceForSidebarMutation(id: workspaceId)
            } else {
                named = resolveWorkspace(from: workspaceArg, workspaceManager: workspaceManager)
            }
            guard let workspace = workspaceFollowingPanel(UUID(uuidString: panelArg), named: named) else {
                result = "ERROR: Tab not found"
                return
            }
            guard let panelId = UUID(uuidString: panelArg),
                  workspace.panels[panelId] != nil else {
                result = "ERROR: Panel not found"
                return
            }
            // C11H-319: `notify_needs_you` may lead its payload with the ask's
            // `ask=<session>/<request>` token, so a repeat of one ask sounds once.
            var payload = payload
            var ask: NeedsYouAsk?
            if origin == .needsYou, payload.hasPrefix(NeedsYouAsk.tokenPrefix) {
                let split = payload.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                ask = NeedsYouAsk(token: split[0])
                payload = split.count > 1 ? split[1] : ""
            }
            let (title, subtitle, body) = parseNotificationPayload(payload)
            TerminalNotificationStore.shared.addNotification(
                workspaceId: workspace.id,
                surfaceId: panelId,
                title: title,
                subtitle: subtitle,
                body: body,
                origin: origin,
                ask: ask
            )
        }
        return result
    }

    func listNotifications() -> String {
        var result = ""
        v2MainSync {
            let lines = TerminalNotificationStore.shared.notifications.enumerated().map { index, notification in
                let surfaceText = notification.surfaceId?.uuidString ?? "none"
                let readText = notification.isRead ? "read" : "unread"
                return "\(index):\(notification.id.uuidString)|\(notification.workspaceId.uuidString)|\(surfaceText)|\(readText)|\(notification.title)|\(notification.subtitle)|\(notification.body)"
            }
            result = lines.joined(separator: "\n")
        }
        return result.isEmpty ? "No notifications" : result
    }

    func clearNotifications(_ args: String) -> String {
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            v2MainSync {
                TerminalNotificationStore.shared.clearAll()
            }
            return "OK"
        }
        let parsed = parseOptions(trimmed)
        guard let tabOption = parsed.options["tab"],
              !tabOption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "ERROR: Usage: clear_notifications [--tab=X [--panel=Y]]"
        }
        let rawPanel = parsed.options["panel"] ?? parsed.options["surface"]
        let panelId: UUID?
        if let rawPanel {
            guard let id = UUID(uuidString: rawPanel) else { return "ERROR: Invalid originating tab" }
            panelId = id
        } else {
            panelId = nil
        }
        var workspaceId: UUID?
        v2MainSync {
            if let workspace = resolveWorkspaceForReport(trimmed) {
                workspaceId = workspace.id
            }
        }
        guard let workspaceId else {
            return "ERROR: Tab not found"
        }
        var result = "OK"
        v2MainSync {
            if let panelId {
                guard let workspace = workspaceForSidebarMutation(id: workspaceId),
                      workspace.panels[panelId] != nil else {
                    result = "ERROR: Tab not found"
                    return
                }
                TerminalNotificationStore.shared.clearNotifications(forWorkspaceId: workspaceId, surfaceId: panelId)
            } else {
                TerminalNotificationStore.shared.clearNotifications(forWorkspaceId: workspaceId)
            }
        }
        return result
    }

    func setAppFocusOverride(_ arg: String) -> String {
        let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch trimmed {
        case "active", "1", "true":
            AppFocusState.overrideIsFocused = true
            return "OK"
        case "inactive", "0", "false":
            AppFocusState.overrideIsFocused = false
            return "OK"
        case "clear", "none", "":
            AppFocusState.overrideIsFocused = nil
            return "OK"
        default:
            return "ERROR: Expected active, inactive, or clear"
        }
    }

    func simulateAppDidBecomeActive() -> String {
        v2MainSync {
            AppDelegate.shared?.applicationDidBecomeActive(
                Notification(name: NSApplication.didBecomeActiveNotification)
            )
        }
        return "OK"
    }

#if DEBUG
    func focusFromNotification(_ args: String) -> String {
        guard let workspaceManager else { return "ERROR: TabManager not available" }
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        let workspaceArg = parts.first ?? ""
        let surfaceArg = parts.count > 1 ? parts[1] : ""

        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspace(from: workspaceArg, workspaceManager: workspaceManager) else {
                result = "ERROR: Tab not found"
                return
            }
            let surfaceId = surfaceArg.isEmpty ? nil : resolveSurfaceId(from: surfaceArg, workspace: workspace)
            if !surfaceArg.isEmpty && surfaceId == nil {
                result = "ERROR: Surface not found"
                return
            }
            if !workspaceManager.focusTabFromNotification(workspace.id, surfaceId: surfaceId) {
                result = "ERROR: Focus failed"
            }
        }
        return result
    }

    func flashCount(_ args: String) -> String {
        guard let workspaceManager else { return "ERROR: TabManager not available" }
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ERROR: Missing surface id or index" }

        var result = "ERROR: Surface not found"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                result = "ERROR: No tab selected"
                return
            }
            guard let surfaceId = resolveSurfaceId(from: trimmed, workspace: workspace) else {
                result = "ERROR: Surface not found"
                return
            }
            let count = GhosttySurfaceScrollView.flashCount(for: surfaceId)
            result = "OK \(count)"
        }
        return result
    }

    func resetFlashCounts() -> String {
        v2MainSync {
            GhosttySurfaceScrollView.resetFlashCounts()
        }
        return "OK"
    }

#if DEBUG
    private struct PanelSnapshotState: Sendable {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let rgba: Data
    }

    /// Most tests run single-threaded but socket handlers can be invoked concurrently.
    /// Keep snapshot bookkeeping simple and thread-safe.
    private static let panelSnapshotLock = NSLock()
    private static var panelSnapshots: [UUID: PanelSnapshotState] = [:]

    func panelSnapshotReset(_ args: String) -> String {
        guard let workspaceManager else { return "ERROR: TabManager not available" }
        let panelArg = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !panelArg.isEmpty else { return "ERROR: Usage: panel_snapshot_reset <panel_id|idx>" }

        var result = "ERROR: No tab selected"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                return
            }
            guard let panelId = resolveSurfaceId(from: panelArg, workspace: workspace) else {
                result = "ERROR: Surface not found"
                return
            }
            Self.panelSnapshotLock.lock()
            Self.panelSnapshots.removeValue(forKey: panelId)
            Self.panelSnapshotLock.unlock()
            result = "OK"
        }

        return result
    }

    private static func makePanelSnapshot(from cgImage: CGImage) -> PanelSnapshotState? {
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var data = Data(count: bytesPerRow * height)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ok: Bool = data.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            guard let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { return nil }

        return PanelSnapshotState(width: width, height: height, bytesPerRow: bytesPerRow, rgba: data)
    }

    private static func countChangedPixels(previous: PanelSnapshotState, current: PanelSnapshotState) -> Int {
        // Any mismatch means we can't sensibly diff; treat as a fresh snapshot.
        guard previous.width == current.width,
              previous.height == current.height,
              previous.bytesPerRow == current.bytesPerRow else {
            return -1
        }

        let threshold = 8 // ignore tiny per-channel jitter
        var changed = 0

        previous.rgba.withUnsafeBytes { prevRaw in
            current.rgba.withUnsafeBytes { curRaw in
                guard let prev = prevRaw.bindMemory(to: UInt8.self).baseAddress,
                      let cur = curRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return
                }

                let count = min(prevRaw.count, curRaw.count)
                var i = 0
                while i + 3 < count {
                    let dr = abs(Int(prev[i]) - Int(cur[i]))
                    let dg = abs(Int(prev[i + 1]) - Int(cur[i + 1]))
                    let db = abs(Int(prev[i + 2]) - Int(cur[i + 2]))
                    // Skip alpha channel at i+3.
                    if dr + dg + db > threshold {
                        changed += 1
                    }
                    i += 4
                }
            }
        }

        return changed
    }

    func panelSnapshot(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ERROR: Usage: panel_snapshot <panel_id|idx> [label]" }

        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        let panelArg = parts.first ?? ""
        let label = parts.count > 1 ? parts[1] : ""

        // Generate unique ID for this snapshot/screenshot
        let timestamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "+", with: "_")
        let shortId = UUID().uuidString.prefix(8)
        let snapshotId = "\(timestamp)_\(shortId)"

        let outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-screenshots")
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let filename = label.isEmpty ? "\(snapshotId).png" : "\(label)_\(snapshotId).png"
        let outputPath = outputDir.appendingPathComponent(filename)

        var result = "ERROR: No tab selected"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                return
            }

            guard let panelId = resolveSurfaceId(from: panelArg, workspace: workspace),
                  let terminalPanel = workspace.terminalPanel(for: panelId) else {
                result = "ERROR: Terminal surface not found"
                return
            }

            // Capture the terminal's IOSurface directly, avoiding Screen Recording permissions.
            let view = terminalPanel.hostedView
            var cgImage = view.debugCopyIOSurfaceCGImage()
            if cgImage == nil {
                // If the surface is mid-attach we may not have contents yet. Nudge a draw and retry once.
                terminalPanel.surface.forceRefresh(reason: "terminalController.debugCopyIOSurfaceRetry")
                cgImage = view.debugCopyIOSurfaceCGImage()
            }
            guard let cgImage else {
                result = "ERROR: Failed to capture panel image"
                return
            }

            guard let current = Self.makePanelSnapshot(from: cgImage) else {
                result = "ERROR: Failed to read panel pixels"
                return
            }

            var changedPixels = -1
            Self.panelSnapshotLock.lock()
            if let previous = Self.panelSnapshots[panelId] {
                changedPixels = Self.countChangedPixels(previous: previous, current: current)
            }
            Self.panelSnapshots[panelId] = current
            Self.panelSnapshotLock.unlock()

            // Save PNG for postmortem debugging.
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
                result = "ERROR: Failed to encode PNG"
                return
            }

            do {
                try pngData.write(to: outputPath)
            } catch {
                result = "ERROR: Failed to write file: \(error.localizedDescription)"
                return
            }

            result = "OK \(panelId.uuidString) \(changedPixels) \(current.width) \(current.height) \(outputPath.path)"
        }

        return result
    }
#endif

    private struct LayoutDebugSelectedPanel: Codable, Sendable {
        let paneId: String
        let paneFrame: PixelRect?
        let selectedBonsplitTabId: String?
        let panelId: String?
        let panelType: String?
        let inWindow: Bool?
        let hidden: Bool?
        let viewFrame: PixelRect?
        let splitViews: [LayoutDebugSplitView]?

        // C11-248: the debug payload speaks workspace > area > tab. Only in-repo test
        // harnesses read it, so there are no legacy twins.
        enum CodingKeys: String, CodingKey {
            case paneId = "areaId"
            case paneFrame = "areaFrame"
            case selectedBonsplitTabId
            case panelId = "tabId"
            case panelType = "tabType"
            case inWindow
            case hidden
            case viewFrame
            case splitViews
        }
    }

    private struct LayoutDebugSplitView: Codable, Sendable {
        let isVertical: Bool
        let dividerThickness: Double
        let bounds: PixelRect
        let frame: PixelRect?
        let arrangedSubviewFrames: [PixelRect]
        let normalizedDividerPosition: Double?
    }

    private struct LayoutDebugResponse: Codable, Sendable {
        let layout: LayoutSnapshot
        let selectedPanels: [LayoutDebugSelectedPanel]
        let mainWindowNumber: Int?
        let keyWindowNumber: Int?

        enum CodingKeys: String, CodingKey {
            case layout
            case selectedPanels = "selectedTabs"
            case mainWindowNumber
            case keyWindowNumber
        }
    }

    func layoutDebug() -> String {
        guard let workspaceManager else { return "ERROR: TabManager not available" }

        var result = "ERROR: No tab selected"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                return
            }

            let layout = workspace.bonsplitController.layoutSnapshot()
            var paneFrames: [String: PixelRect] = [:]
            for pane in layout.panes {
                paneFrames[pane.paneId] = pane.frame
            }

            func isHiddenOrAncestorHidden(_ view: NSView) -> Bool {
                if view.isHidden { return true }
                var current = view.superview
                while let v = current {
                    if v.isHidden { return true }
                    current = v.superview
                }
                return false
            }

            func windowFrame(for view: NSView) -> CGRect? {
                guard view.window != nil else { return nil }
                // Prefer the view's frame as laid out by its superview. Some AppKit views
                // (notably scroll views) can temporarily report stale bounds during reparenting.
                if let superview = view.superview {
                    return superview.convert(view.frame, to: nil)
                }
                return view.convert(view.bounds, to: nil)
            }

            func splitViewInfos(for view: NSView) -> [LayoutDebugSplitView] {
                var infos: [LayoutDebugSplitView] = []
                var current: NSView? = view
                var depth = 0
                while let v = current, depth < 12 {
                    if let sv = v as? NSSplitView {
                        // The split view can be mid-update during bonsplit structural changes; force a layout
                        // pass so our debug snapshot reflects the real state.
                        sv.layoutSubtreeIfNeeded()
                        let isVertical = sv.isVertical
                        let dividerThickness = Double(sv.dividerThickness)
                        let bounds = PixelRect(from: sv.bounds)
                        let frame = windowFrame(for: sv).map { PixelRect(from: $0) }
                        let arranged = sv.arrangedSubviews
                        let arrangedFrames = arranged.compactMap { windowFrame(for: $0).map { PixelRect(from: $0) } }

                        // Approximate divider position from the first arranged subview's size.
                        let totalSize: CGFloat = isVertical ? sv.bounds.width : sv.bounds.height
                        let availableSize = max(totalSize - sv.dividerThickness, 0)
                        var normalized: Double? = nil
                        if availableSize > 0, let first = arranged.first {
                            let dividerPos = isVertical ? first.frame.width : first.frame.height
                            normalized = Double(dividerPos / availableSize)
                        }

                        infos.append(LayoutDebugSplitView(
                            isVertical: isVertical,
                            dividerThickness: dividerThickness,
                            bounds: bounds,
                            frame: frame,
                            arrangedSubviewFrames: arrangedFrames,
                            normalizedDividerPosition: normalized
                        ))
                    }
                    current = v.superview
                    depth += 1
                }
                return infos
            }

            let selectedPanels: [LayoutDebugSelectedPanel] = workspace.bonsplitController.allPaneIds.map { paneId in
                let paneIdStr = paneId.id.uuidString
                let paneFrame = paneFrames[paneIdStr]
                let selectedBonsplitTabId = layout.panes.first(where: { $0.paneId == paneIdStr })?.selectedTabId

	                guard let selectedBonsplitTab = workspace.bonsplitController.selectedTab(inPane: paneId) else {
	                    return LayoutDebugSelectedPanel(
	                        paneId: paneIdStr,
	                        paneFrame: paneFrame,
	                        selectedBonsplitTabId: selectedBonsplitTabId,
	                        panelId: nil,
	                        panelType: nil,
	                        inWindow: nil,
	                        hidden: nil,
	                        viewFrame: nil,
	                        splitViews: nil
	                    )
	                }

	                guard let panelId = workspace.tabIdFromBonsplitTabId(selectedBonsplitTab.id),
	                      let panel = workspace.panels[panelId] else {
	                    return LayoutDebugSelectedPanel(
	                        paneId: paneIdStr,
	                        paneFrame: paneFrame,
	                        selectedBonsplitTabId: selectedBonsplitTabId,
	                        panelId: nil,
	                        panelType: nil,
	                        inWindow: nil,
	                        hidden: nil,
	                        viewFrame: nil,
	                        splitViews: nil
	                    )
	                }

                if let tp = panel as? TerminalPanel {
                    let viewRect = windowFrame(for: tp.hostedView).map { PixelRect(from: $0) }
                    let splitViews = splitViewInfos(for: tp.hostedView)
		                    return LayoutDebugSelectedPanel(
	                        paneId: paneIdStr,
	                        paneFrame: paneFrame,
	                        selectedBonsplitTabId: selectedBonsplitTabId,
	                        panelId: panelId.uuidString,
	                        panelType: tp.panelType.rawValue,
	                        inWindow: tp.surface.isViewInWindow,
	                        hidden: isHiddenOrAncestorHidden(tp.hostedView),
	                        viewFrame: viewRect,
	                        splitViews: splitViews
	                    )
	                }

                if let bp = panel as? BrowserPanel {
                    let viewRect = windowFrame(for: bp.webView).map { PixelRect(from: $0) }
                    let splitViews = splitViewInfos(for: bp.webView)
		                    return LayoutDebugSelectedPanel(
	                        paneId: paneIdStr,
	                        paneFrame: paneFrame,
	                        selectedBonsplitTabId: selectedBonsplitTabId,
	                        panelId: panelId.uuidString,
	                        panelType: bp.panelType.rawValue,
	                        inWindow: bp.webView.window != nil,
	                        hidden: isHiddenOrAncestorHidden(bp.webView),
	                        viewFrame: viewRect,
	                        splitViews: splitViews
	                    )
	                }

	                return LayoutDebugSelectedPanel(
	                    paneId: paneIdStr,
	                    paneFrame: paneFrame,
	                    selectedBonsplitTabId: selectedBonsplitTabId,
	                    panelId: panelId.uuidString,
	                    panelType: panel.panelType.rawValue,
	                    inWindow: nil,
	                    hidden: nil,
	                    viewFrame: nil,
	                    splitViews: nil
	                )
	            }

            let payload = LayoutDebugResponse(
                layout: layout,
                selectedPanels: selectedPanels,
                mainWindowNumber: NSApp.mainWindow?.windowNumber,
                keyWindowNumber: NSApp.keyWindow?.windowNumber
            )

            let encoder = JSONEncoder()
            guard let data = try? encoder.encode(payload),
                  let json = String(data: data, encoding: .utf8) else {
                result = "ERROR: Failed to encode layout_debug"
                return
            }

            result = "OK \(json)"
        }
        return result
    }

    func emptyPanelCount() -> String {
        var result = "OK 0"
        v2MainSync {
            result = "OK \(DebugUIEventCounters.emptyPanelAppearCount)"
        }
        return result
    }

    func resetEmptyPanelCount() -> String {
        v2MainSync {
            DebugUIEventCounters.resetEmptyPanelAppearCount()
        }
        return "OK"
    }

    func bonsplitUnderflowCount() -> String {
        var result = "OK 0"
        v2MainSync {
#if DEBUG
            result = "OK \(BonsplitDebugCounters.arrangedSubviewUnderflowCount)"
#else
            result = "OK 0"
#endif
        }
        return result
    }

    func resetBonsplitUnderflowCount() -> String {
        v2MainSync {
#if DEBUG
            BonsplitDebugCounters.reset()
#endif
        }
        return "OK"
    }

    func captureScreenshot(_ args: String) -> String {
        // Parse optional label from args
        let label = args.trimmingCharacters(in: .whitespacesAndNewlines)

        // Generate unique ID for this screenshot
        let timestamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "+", with: "_")
        let shortId = UUID().uuidString.prefix(8)
        let screenshotId = "\(timestamp)_\(shortId)"

        // Determine output path
        let outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-screenshots")
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let filename = label.isEmpty ? "\(screenshotId).png" : "\(label)_\(screenshotId).png"
        let outputPath = outputDir.appendingPathComponent(filename)

        // Capture the main window on main thread
        var captureError: String?
        v2MainSync {
            guard let window = NSApp.mainWindow ?? NSApp.windows.first else {
                captureError = "No window available"
                return
            }

            // Get window's CGWindowID
            let windowNumber = CGWindowID(window.windowNumber)

            // Capture the window using CGWindowListCreateImage
            guard let cgImage = CGWindowListCreateImage(
                .null,  // Capture just the window bounds
                .optionIncludingWindow,
                windowNumber,
                [.boundsIgnoreFraming, .nominalResolution]
            ) else {
                captureError = "Failed to capture window image"
                return
            }

            // Convert to NSBitmapImageRep and save as PNG
            let bitmap = NSBitmapImageRep(cgImage: cgImage)
            guard let pngData = bitmap.representation(using: .png, properties: [:]) else {
                captureError = "Failed to create PNG data"
                return
            }

            do {
                try pngData.write(to: outputPath)
            } catch {
                captureError = "Failed to write file: \(error.localizedDescription)"
            }
        }

        if let error = captureError {
            return "ERROR: \(error)"
        }

        // Return OK with screenshot ID and path for easy reference
        return "OK \(screenshotId) \(outputPath.path)"
    }
#endif

    func parseSplitDirection(_ value: String) -> SplitDirection? {
        switch value.lowercased() {
        case "left", "l":
            return .left
        case "right", "r":
            return .right
        case "up", "u":
            return .up
        case "down", "d":
            return .down
        default:
            return nil
        }
    }

    private func resolveWorkspace(from arg: String, workspaceManager: WorkspaceManager) -> Workspace? {
        let trimmed = arg.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard let selected = workspaceManager.selectedWorkspaceId else { return nil }
            return workspaceManager.workspaces.first(where: { $0.id == selected })
        }

        if let uuid = UUID(uuidString: trimmed) {
            return workspaceManager.workspaces.first(where: { $0.id == uuid })
        }

        if let index = Int(trimmed), index >= 0, index < workspaceManager.workspaces.count {
            return workspaceManager.workspaces[index]
        }

        return nil
    }

    func orderedPanels(in workspace: Workspace) -> [any Panel] {
        // Use bonsplit's tab ordering as the source of truth. This avoids relying on
        // Dictionary iteration order, and prevents indexing into panels that aren't
        // actually present in bonsplit anymore.
        let orderedBonsplitTabIds = workspace.bonsplitController.allTabIds
        var result: [any Panel] = []
        var seen = Set<UUID>()

        for bonsplitTabId in orderedBonsplitTabIds {
            guard let panelId = workspace.tabIdFromBonsplitTabId(bonsplitTabId),
                  let panel = workspace.panels[panelId] else { continue }
            result.append(panel)
            seen.insert(panelId)
        }

        // Defensive: include any orphaned panels in a stable order at the end.
        let orphans = workspace.panels.values
            .filter { !seen.contains($0.id) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        result.append(contentsOf: orphans)

        return result
    }

    private func resolveTerminalPanel(from arg: String, workspaceManager: WorkspaceManager) -> TerminalPanel? {
        guard let workspaceId = workspaceManager.selectedWorkspaceId,
              let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
            return nil
        }

        if let uuid = UUID(uuidString: arg) {
            return workspace.terminalPanel(for: uuid)
        }

        if let index = Int(arg), index >= 0 {
            let panels = orderedPanels(in: workspace)
            guard index < panels.count else { return nil }
            return panels[index] as? TerminalPanel
        }

        return nil
    }

    private func resolveTerminalSurface(from arg: String, workspaceManager: WorkspaceManager, waitUpTo timeout: TimeInterval = 0.6) -> ghostty_surface_t? {
        guard let terminalPanel = resolveTerminalPanel(from: arg, workspaceManager: workspaceManager) else { return nil }
        return waitForTerminalSurface(terminalPanel, waitUpTo: timeout)
    }

    func waitForTerminalSurface(_ terminalPanel: TerminalPanel, waitUpTo timeout: TimeInterval = 0.6) -> ghostty_surface_t? {
        if let surface = terminalPanel.surface.surface { return surface }

        let terminalSurface = terminalPanel.surface
        terminalSurface.requestBackgroundSurfaceStartIfNeeded()
        _ = v2AwaitCallback(timeout: timeout) { finish in
            var readyObserver: NSObjectProtocol?
            var hostedViewObserver: NSObjectProtocol?
            let finishOnce: () -> Void = {
                if let readyObserver {
                    NotificationCenter.default.removeObserver(readyObserver)
                }
                if let hostedViewObserver {
                    NotificationCenter.default.removeObserver(hostedViewObserver)
                }
                finish(())
            }

            readyObserver = NotificationCenter.default.addObserver(
                forName: .terminalSurfaceDidBecomeReady,
                object: terminalSurface,
                queue: .main
            ) { _ in
                finishOnce()
            }
            hostedViewObserver = NotificationCenter.default.addObserver(
                forName: .terminalSurfaceHostedViewDidMoveToWindow,
                object: terminalSurface,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    if terminalSurface.surface != nil {
                        finishOnce()
                    }
                }
            }

            if terminalSurface.surface != nil {
                finishOnce()
            }
        }

        return terminalPanel.surface.surface
    }

    private func resolveSurface(from arg: String, workspaceManager: WorkspaceManager) -> ghostty_surface_t? {
        // Backwards compatibility: resolve a terminal surface by panel UUID or a stable index.
        // Use a slightly longer wait to reduce flakiness during bonsplit/layout restructures.
        return resolveTerminalSurface(from: arg, workspaceManager: workspaceManager, waitUpTo: 2.0)
    }

    private func resolveSurfaceId(from arg: String, workspace: Workspace) -> UUID? {
        if let uuid = UUID(uuidString: arg) ?? v2ResolveHandleRef(arg), workspace.panels[uuid] != nil {
            return uuid
        }

        if let index = Int(arg), index >= 0 {
            let panels = orderedPanels(in: workspace)
            guard index < panels.count else { return nil }
            return panels[index].id
        }

        return nil
    }

    private func parseNotificationPayload(_ args: String) -> (String, String, String) {
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("Notification", "", "") }
        let parts = trimmed.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        let title = parts.count > 0 ? parts[0].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let subtitle = parts.count > 2 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let body = parts.count > 2
            ? parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
            : (parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespacesAndNewlines) : "")
        return (title.isEmpty ? "Notification" : title, subtitle, body)
    }

    func closeWorkspace(_ workspaceId: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }
        guard let uuid = UUID(uuidString: workspaceId) else { return "ERROR: Invalid tab ID" }

        var success = false
        var held = false
        v2MainSync {
            if let workspace = workspaceManager.workspaces.first(where: { $0.id == uuid }) {
                held = Self.heldPageRefusal(closing: workspace.panels.keys) != nil
                guard !held else { return }
                workspaceManager.closeWorkspace(workspace)
                success = true
            }
        }
        if held { return "ERROR: " + OperatorOnlyHold.refusalMessage }
        return success ? "OK" : "ERROR: Tab not found"
    }

    func selectWorkspace(_ arg: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        var success = false
        v2MainSync {
            // Try as UUID first
            if let uuid = UUID(uuidString: arg) {
                if let workspace = workspaceManager.workspaces.first(where: { $0.id == uuid }) {
                    workspaceManager.selectWorkspace(workspace)
                    success = true
                }
            }
            // Try as index
            else if let index = Int(arg), index >= 0, index < workspaceManager.workspaces.count {
                workspaceManager.selectWorkspace(at: index)
                success = true
            }
        }
        return success ? "OK" : "ERROR: Tab not found"
    }

    func currentWorkspace() -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        var result: String = ""
        v2MainSync {
            if let id = workspaceManager.selectedWorkspaceId {
                result = id.uuidString
            }
        }
        return result.isEmpty ? "ERROR: No tab selected" : result
    }

    /// The raw socket key/text write every v1 and v2 send path ends in. It
    /// takes part in the tab's input transactions (it waits behind another
    /// writer's paste-then-Return), records a bare Return as a submit edge,
    /// and records typed text as a draft, in event order.
    private func sendKeyEvent(
        surface: ghostty_surface_t,
        keycode: UInt32,
        mods: ghostty_input_mods_e = GHOSTTY_MODS_NONE,
        text: String? = nil,
        unshiftedCodepoint: UInt32 = 0,
        releaseAfterPress: Bool = false,
        stillLive: @escaping () -> ghostty_surface_t? = { nil }
    ) {
        guard let terminalSurface = TerminalSurface.owning(surface) else {
            Self.writeKeyEvent(surface: surface, keycode: keycode, mods: mods, text: text,
                               unshiftedCodepoint: unshiftedCodepoint,
                               releaseAfterPress: releaseAfterPress, stillLive: stillLive)
            return
        }
        terminalSurface.writeOrDefer { [weak terminalSurface] in
            guard let terminalSurface, let live = terminalSurface.surface else { return }
            let isReturn = keycode == UInt32(kVK_Return) && mods == GHOSTTY_MODS_NONE
            // C11-407: read the composer before the Return, so a Return that
            // had nothing to submit can be taken back once the screen shows it.
            let noOpProbe = isReturn ? Self.noOpReturnProbe(for: terminalSurface) : nil
            Self.writeKeyEvent(surface: live, keycode: keycode, mods: mods, text: text,
                               unshiftedCodepoint: unshiftedCodepoint,
                               releaseAfterPress: releaseAfterPress, stillLive: stillLive)
            // C11-748: every socket key counts, including a control key that is no draft and moves no stamp.
            terminalSurface.socketKeyWrites &+= 1
            if isReturn {
                // A socket-sent Return submits whatever is in the input
                // line, exactly like a typed Return.
                PanelLivenessDeriver.onAgentLifecycleChanged(
                    surfaceId: terminalSurface.id,
                    workspaceId: terminalSurface.workspaceId,
                    activity: .working,
                    source: .submit
                )
                Self.checkNoOpReturn(noOpProbe, for: terminalSurface)
            } else if keycode == UInt32(kVK_Escape), mods == GHOSTTY_MODS_NONE {
                MainActor.assumeIsolated {
                    AppDelegate.shared?.workspaceContainingPanel(
                        panelId: terminalSurface.id,
                        preferredWorkspaceId: terminalSurface.workspaceId
                    )?.workspace.noteClaudeEscape(surfaceId: terminalSurface.id)
                }
            } else if Self.socketKeyTextIsDraft(mods: mods, text: text) {
                // Typed text sits in the input line until a Return: a draft.
                terminalSurface.lastOperatorKeyAt = Date()
            }
        }
    }

    /// The panel's own composer read before a socket Return (C11-407). Nil
    /// for a panel that takes no stdin mail or holds something to submit.
    static func noOpReturnProbe(for terminalSurface: TerminalSurface) -> MailboxNoOpReturn.Probe? {
        MainActor.assumeIsolated {
            AppDelegate.shared?.workspaceContainingPanel(
                panelId: terminalSurface.id,
                preferredWorkspaceId: terminalSurface.workspaceId
            )?.workspace.mailboxNoOpReturnProbe(surfaceId: terminalSurface.id)
        }
    }

    static func noOpReturnRead(for terminalSurface: TerminalSurface) -> MailboxNoOpReturn.Read? {
        MainActor.assumeIsolated {
            AppDelegate.shared?.workspaceContainingPanel(
                panelId: terminalSurface.id,
                preferredWorkspaceId: terminalSurface.workspaceId
            )?.workspace.socketReturnInputRead(surfaceId: terminalSurface.id)
        }
    }

    static func checkNoOpReturn(_ probe: MailboxNoOpReturn.Probe?, for terminalSurface: TerminalSurface) {
        guard let probe else { return }
        MainActor.assumeIsolated {
            AppDelegate.shared?.workspaceContainingPanel(
                panelId: terminalSurface.id,
                preferredWorkspaceId: terminalSurface.workspaceId
            )?.workspace.checkMailboxNoOpReturn(surfaceId: terminalSurface.id, probe: probe)
        }
    }

    /// Ctrl letters carry encoder metadata, not composer text. Recording an
    /// interrupt as a draft would keep C11-257's idle mailbox push buffered.
    static func socketKeyTextIsDraft(mods: ghostty_input_mods_e, text: String?) -> Bool {
        guard mods.rawValue & GHOSTTY_MODS_CTRL.rawValue == 0, let text else { return false }
        return !text.isEmpty && text != "\r" && text != "\n"
    }

    #if DEBUG
    /// Native-call substitution for executable press/check/release tests. The
    /// event's text pointer is valid only during this call, just like Ghostty's.
    static var socketKeyEventSinkForTesting: ((ghostty_surface_t, ghostty_input_key_s) -> Void)?
    #endif

    private static func emitSocketKeyEvent(_ surface: ghostty_surface_t, _ event: ghostty_input_key_s) {
        #if DEBUG
        if let sink = socketKeyEventSinkForTesting {
            sink(surface, event)
            return
        }
        #endif
        _ = ghostty_surface_key(surface, event)
    }

    static func writeKeyEvent(
        surface: ghostty_surface_t,
        keycode: UInt32,
        mods: ghostty_input_mods_e,
        text: String?,
        unshiftedCodepoint: UInt32 = 0,
        releaseAfterPress: Bool = false,
        stillLive: () -> ghostty_surface_t? = { nil }
    ) {
        var keyEvent = ghostty_input_key_s()
        keyEvent.action = GHOSTTY_ACTION_PRESS
        keyEvent.keycode = keycode
        keyEvent.mods = mods
        keyEvent.consumed_mods = GHOSTTY_MODS_NONE
        keyEvent.unshifted_codepoint = unshiftedCodepoint
        keyEvent.composing = false
        func writePressAndRelease() {
            emitSocketKeyEvent(surface, keyEvent)
            // A native key callback can tear down or replace the surface. Use
            // the actual press target (including deferred writes), never its
            // replacement, for the matching release.
            if releaseAfterPress,
               let releaseTarget = SendKeyRelease.target(pressed: surface, current: stillLive()) {
                keyEvent.action = GHOSTTY_ACTION_RELEASE
                emitSocketKeyEvent(releaseTarget, keyEvent)
            }
        }
        if let text {
            text.withCString { ptr in
                keyEvent.text = ptr
                writePressAndRelease()
            }
        } else {
            keyEvent.text = nil
            writePressAndRelease()
        }
    }

    private func sendTextEvent(surface: ghostty_surface_t, text: String) {
        sendKeyEvent(surface: surface, keycode: 0, text: text)
    }

    enum SocketTextChunk: Equatable {
        case text(String)
        case control(UnicodeScalar)
    }

    nonisolated static func socketTextChunks(_ text: String) -> [SocketTextChunk] {
        guard !text.isEmpty else { return [] }

        var chunks: [SocketTextChunk] = []
        chunks.reserveCapacity(8)
        var bufferedText = ""
        bufferedText.reserveCapacity(text.count)

        func flushBufferedText() {
            guard !bufferedText.isEmpty else { return }
            chunks.append(.text(bufferedText))
            bufferedText.removeAll(keepingCapacity: true)
        }

        for scalar in text.unicodeScalars {
            if isSocketControlScalar(scalar) {
                flushBufferedText()
                chunks.append(.control(scalar))
            } else {
                bufferedText.unicodeScalars.append(scalar)
            }
        }
        flushBufferedText()
        return chunks
    }

    /// C11-173: whether a `send` payload should be delivered as a real paste
    /// (`ghostty_surface_text`, which frames it in bracketed-paste markers when
    /// the app has that mode on) instead of as a burst of synthetic key events.
    ///
    /// Key-event delivery turns every embedded newline into a Return, so a
    /// multi-line payload sent to an agent TUI either fragments into one turn
    /// per line or trips the TUI's timing-based paste heuristic and swallows the
    /// submit. Neither is a delivered message. A paste is framed: the TUI knows
    /// exactly where the payload ends, embedded newlines stay literal, and the
    /// Return that follows is unambiguously a submit.
    ///
    /// Payloads carrying control bytes are keystroke sequences (escape codes,
    /// completion, an interrupt), not prose — those keep the key-event path.
    /// This is not a preference: Ghostty's paste encoder *replaces* control
    /// bytes with spaces (`input/paste.zig` mirrors xterm's strip list — NUL,
    /// ESC, DEL, and the tty control chars including 0x03 VINTR and 0x04 VEOF),
    /// so pasting `c11 send $'\x03'` would type a space instead of interrupting
    /// the target. Any C0 byte other than the newlines therefore goes out as a
    /// key event, exactly as it did before.
    nonisolated static func socketTextIsPasteDeliverable(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x0D:
                continue // newlines are payload content on the paste path
            case 0x00...0x1F, 0x7F:
                return false
            default:
                continue
            }
        }
        return true
    }

    /// Strip the trailing newlines a caller tacked on to mean "and submit".
    /// The submit is a real Return key event now, so a trailing newline inside
    /// the payload would only add a blank line to the composer.
    nonisolated static func trimmingTrailingNewlines(_ text: String) -> String {
        var body = text
        while let last = body.unicodeScalars.last, last.value == 0x0A || last.value == 0x0D {
            body.unicodeScalars.removeLast()
        }
        return body
    }

    /// Write a socket `send` payload into a live surface and, when asked,
    /// submit it. See `socketTextIsPasteDeliverable` for why prose goes through
    /// the paste path and keystroke sequences do not.
    ///
    /// Newline rule: *interior* newlines are content — on the paste path they
    /// stay literal, so a multi-line brief arrives whole; on the key path they
    /// are the Returns the caller spelled out. A *trailing* newline means "and
    /// press Enter", which is what a caller writing `send --no-submit 'cmd\n'`
    /// has always meant. It is stripped from the body on *both* paths and
    /// reissued as the single submit Return, so neither `submit` nor a trailing
    /// newline can produce two. Raw/paste opts into preserveNewlines: its
    /// newline bytes remain content and only explicit submit requests Return.
    ///
    /// Returns whether this send requested a Return. When provided, the
    /// completion reports whether the Return was actually dispatched after
    /// the delayed composer check.
    @MainActor
    @discardableResult
    func deliverSocketSendText(
        _ text: String,
        submit: Bool,
        preserveNewlines: Bool = false,
        terminalSurface: TerminalSurface,
        surface: ghostty_surface_t,
        feedAnswerGate: FailClosedCommitGate<FeedAnswerSubmitOutcome>? = nil,
        onReturnDispatched: ((Bool) -> Void)? = nil
    ) -> Bool {
        let delivery = SendTextDelivery(text, submit: submit, preserveNewlines: preserveNewlines)
        let body = delivery.body
        let wantsReturn = delivery.wantsReturn
        let operatorInputAtDispatch = terminalSurface.lastOperatorInputAt
        let inputGenerationAtDispatch = terminalSurface.captureInputGeneration()

        // One input transaction from the first byte to the submit Return, so
        // no other writer (the mailbox push, another send, the text box)
        // lands in the paste-settle window. If one is in flight, this runs
        // after it; the live surface is re-read then.
        terminalSurface.performInputTransaction { [weak self, weak terminalSurface] finish in
            guard let self, let terminalSurface else {
                onReturnDispatched?(false)
                return finish()
            }
            guard let surface = terminalSurface.surface else {
                guard feedAnswerGate == nil else {
                    onReturnDispatched?(false)
                    return finish()
                }
                let queued = terminalSurface.queueSocketSendIfDetached(
                    text,
                    submit: submit,
                    preserveNewlines: preserveNewlines
                )
                onReturnDispatched?(queued && wantsReturn)
                return finish()
            }
            guard terminalSurface.isInputGenerationCurrent(inputGenerationAtDispatch) else {
                onReturnDispatched?(false)
                return finish()
            }
            if !body.isEmpty {
                if Self.socketTextIsPasteDeliverable(body) {
                    terminalSurface.writeProgrammaticText(body, marksDraft: false)
                } else {
                    self.sendSocketText(body, surface: surface)
                }
            }
            if wantsReturn {
                // A bare Return (an empty `send` with submit) may have nothing
                // to submit: retain an initial probe for the no-op take-back,
                // and re-read at the paste boundary before sending (C11-407).
                let shouldGuardBareReturn = body.isEmpty && feedAnswerGate == nil
                let initialNoOpRead = shouldGuardBareReturn ? Self.noOpReturnRead(for: terminalSurface) : nil
                var noOpProbe = initialNoOpRead?.probe
                let beforeReturn: (@MainActor () -> Bool)?
                if shouldGuardBareReturn {
                    beforeReturn = { [weak terminalSurface] () -> Bool in
                        guard let terminalSurface else { return true }
                        let refreshedRead = Self.noOpReturnRead(for: terminalSurface)
                        if noOpProbe != nil {
                            noOpProbe = refreshedRead?.probe
                        }
                        return MailboxNoOpReturn.shouldSubmitDelayedReturn(
                            operatorInputAtDispatch: operatorInputAtDispatch,
                            operatorInputAtReturn: terminalSurface.lastOperatorInputAt,
                            dispatchState: initialNoOpRead?.state,
                            freshState: refreshedRead?.state,
                            generationIsCurrent: terminalSurface.isInputGenerationCurrent(inputGenerationAtDispatch)
                        )
                    }
                } else {
                    beforeReturn = nil
                }
                // The Return must land *after* the target has finished
                // ingesting the paste — a Return inside the paste-processing
                // window is silently dropped by Claude Code and codex. Same
                // paste-settle delay the interactive text box uses.
                terminalSurface.scheduleSubmitReturnAfterPasteDelay(
                    then: finish,
                    feedAnswerGate: feedAnswerGate,
                    beforeReturn: beforeReturn,
                    onReturnDispatched: feedAnswerGate == nil ? { [weak terminalSurface] dispatched in
                        if dispatched, let terminalSurface {
                            Self.checkNoOpReturn(noOpProbe, for: terminalSurface)
                        }
                        onReturnDispatched?(dispatched)
                    } : nil
                )
            } else {
                // Text left in the input line without a submit is a draft the
                // mailbox push must not splice onto. Stamped after the write,
                // so it is newer than any Return the key sequence contained.
                if !body.isEmpty {
                    terminalSurface.lastOperatorKeyAt = Date()
                }
                finish()
                onReturnDispatched?(false)
            }
        }
        return wantsReturn
    }

    private nonisolated static func isSocketControlScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x0A, 0x0D, 0x09, 0x1B, 0x7F:
            return true
        default:
            return false
        }
    }

    /// The key a `socketTextChunks` control scalar stands for.
    nonisolated static func socketControlKeycode(_ scalar: UnicodeScalar) -> UInt32? {
        switch scalar.value {
        case 0x0A, 0x0D: return UInt32(kVK_Return)
        case 0x09: return UInt32(kVK_Tab)
        case 0x1B: return UInt32(kVK_Escape)
        case 0x7F: return UInt32(kVK_Delete)
        default: return nil
        }
    }

    private func handleControlScalar(_ scalar: UnicodeScalar, surface: ghostty_surface_t) -> Bool {
        guard let keycode = Self.socketControlKeycode(scalar) else { return false }
        sendKeyEvent(surface: surface, keycode: keycode)
        return true
    }

    private static func keycodeForLetter(_ letter: Character) -> UInt32? {
        switch String(letter).lowercased() {
        case "a": return UInt32(kVK_ANSI_A)
        case "b": return UInt32(kVK_ANSI_B)
        case "c": return UInt32(kVK_ANSI_C)
        case "d": return UInt32(kVK_ANSI_D)
        case "e": return UInt32(kVK_ANSI_E)
        case "f": return UInt32(kVK_ANSI_F)
        case "g": return UInt32(kVK_ANSI_G)
        case "h": return UInt32(kVK_ANSI_H)
        case "i": return UInt32(kVK_ANSI_I)
        case "j": return UInt32(kVK_ANSI_J)
        case "k": return UInt32(kVK_ANSI_K)
        case "l": return UInt32(kVK_ANSI_L)
        case "m": return UInt32(kVK_ANSI_M)
        case "n": return UInt32(kVK_ANSI_N)
        case "o": return UInt32(kVK_ANSI_O)
        case "p": return UInt32(kVK_ANSI_P)
        case "q": return UInt32(kVK_ANSI_Q)
        case "r": return UInt32(kVK_ANSI_R)
        case "s": return UInt32(kVK_ANSI_S)
        case "t": return UInt32(kVK_ANSI_T)
        case "u": return UInt32(kVK_ANSI_U)
        case "v": return UInt32(kVK_ANSI_V)
        case "w": return UInt32(kVK_ANSI_W)
        case "x": return UInt32(kVK_ANSI_X)
        case "y": return UInt32(kVK_ANSI_Y)
        case "z": return UInt32(kVK_ANSI_Z)
        default: return nil
        }
    }

    /// A resolved keystroke: the macOS virtual keycode plus modifier flags to
    /// hand to `ghostty_surface_key`. Ghostty owns the keycode → PTY-bytes
    /// translation, so arrows and friends are emitted as the correct CSI
    /// (normal) or SS3 (application-cursor-keys) sequence for the surface's
    /// current DECCKM mode — which is what drives arrow-select menus in TUIs.
    struct NamedKeyEvent: Equatable {
        let keycode: UInt32
        let mods: ghostty_input_mods_e
        /// C11-173: the text a real keypress would carry. Ghostty's legacy
        /// encoder emits *printable* keys from the event's UTF-8 text, not from
        /// the keycode — so a keycode-only `space` encoded to zero bytes and
        /// `send-key space` was a silent no-op. Editing/navigation keys keep
        /// nil text; Ctrl+letter needs its letter and Unicode codepoint for
        /// Ghostty's Kitty encoder (C11-308, upstream cmux #15928).
        let text: String?
        let unshiftedCodepoint: UInt32

        init(keycode: UInt32, mods: ghostty_input_mods_e, text: String? = nil, unshiftedCodepoint: UInt32 = 0) {
            self.keycode = keycode
            self.mods = mods
            self.text = text
            self.unshiftedCodepoint = unshiftedCodepoint
        }

        static func == (lhs: NamedKeyEvent, rhs: NamedKeyEvent) -> Bool {
            lhs.keycode == rhs.keycode && lhs.mods.rawValue == rhs.mods.rawValue && lhs.text == rhs.text
                && lhs.unshiftedCodepoint == rhs.unshiftedCodepoint
        }
    }

    /// Pure name → keystroke mapping for `send-key`. Kept separate from the
    /// surface-injecting `sendNamedKey` so the vocabulary is unit-testable
    /// without a live surface. Returns nil for an unrecognised name.
    static func namedKeyEvent(for keyName: String) -> NamedKeyEvent? {
        func ev(_ keycode: Int, _ mods: ghostty_input_mods_e = GHOSTTY_MODS_NONE) -> NamedKeyEvent {
            NamedKeyEvent(keycode: UInt32(keycode), mods: mods)
        }
        func printable(_ keycode: Int, _ text: String) -> NamedKeyEvent {
            NamedKeyEvent(keycode: UInt32(keycode), mods: GHOSTTY_MODS_NONE, text: text,
                          unshiftedCodepoint: text.unicodeScalars.first!.value)
        }
        func control(_ keycode: Int, _ text: String) -> NamedKeyEvent {
            NamedKeyEvent(keycode: UInt32(keycode), mods: GHOSTTY_MODS_CTRL, text: text,
                          unshiftedCodepoint: text.unicodeScalars.first!.value)
        }
        let name = keyName.lowercased()
        switch name {
        // Control combinations / signals
        case "ctrl-c", "ctrl+c", "sigint": return control(kVK_ANSI_C, "c")
        case "ctrl-d", "ctrl+d", "eof": return control(kVK_ANSI_D, "d")
        case "ctrl-z", "ctrl+z", "sigtstp": return control(kVK_ANSI_Z, "z")
        case "ctrl-\\", "ctrl+\\", "sigquit": return control(kVK_ANSI_Backslash, "\\")
        // Editing / submission keys
        case "enter", "return": return ev(kVK_Return)
        case "tab": return ev(kVK_Tab)
        case "escape", "esc": return ev(kVK_Escape)
        case "backspace", "bs": return ev(kVK_Delete)
        case "delete", "del", "forward-delete": return ev(kVK_ForwardDelete)
        case "space": return printable(kVK_Space, " ")
        // Arrow keys
        case "up", "arrow-up", "arrowup": return ev(kVK_UpArrow)
        case "down", "arrow-down", "arrowdown": return ev(kVK_DownArrow)
        case "left", "arrow-left", "arrowleft": return ev(kVK_LeftArrow)
        case "right", "arrow-right", "arrowright": return ev(kVK_RightArrow)
        // Navigation keys
        case "home": return ev(kVK_Home)
        case "end": return ev(kVK_End)
        case "pageup", "page-up", "pgup": return ev(kVK_PageUp)
        case "pagedown", "page-down", "pgdn": return ev(kVK_PageDown)
        // Function keys
        case "f1": return ev(kVK_F1)
        case "f2": return ev(kVK_F2)
        case "f3": return ev(kVK_F3)
        case "f4": return ev(kVK_F4)
        case "f5": return ev(kVK_F5)
        case "f6": return ev(kVK_F6)
        case "f7": return ev(kVK_F7)
        case "f8": return ev(kVK_F8)
        case "f9": return ev(kVK_F9)
        case "f10": return ev(kVK_F10)
        case "f11": return ev(kVK_F11)
        case "f12": return ev(kVK_F12)
        default:
            if name.hasPrefix("ctrl-") || name.hasPrefix("ctrl+") {
                let letter = name.dropFirst(5)
                if letter.count == 1, let char = letter.first, let keycode = keycodeForLetter(char) {
                    return NamedKeyEvent(keycode: keycode, mods: GHOSTTY_MODS_CTRL, text: String(char),
                                         unshiftedCodepoint: char.unicodeScalars.first!.value)
                }
            }
            return nil
        }
    }

    func sendNamedKey(_ surface: ghostty_surface_t, keyName: String, stillLive: @escaping () -> ghostty_surface_t?) -> Bool {
        guard let event = Self.namedKeyEvent(for: keyName) else { return false }
        sendKeyEvent(surface: surface, keycode: event.keycode, mods: event.mods, text: event.text,
                     unshiftedCodepoint: event.unshiftedCodepoint, releaseAfterPress: true, stillLive: stillLive)
        return true
    }

    func sendInput(_ text: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        var success = false
        var error: String?
        v2MainSync {
            guard let selectedId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == selectedId }),
                  let terminalPanel = workspace.focusedTerminalPanel else {
                error = "ERROR: No focused terminal"
                return
            }

            guard let surface = resolveTerminalSurface(
                from: terminalPanel.id.uuidString,
                workspaceManager: workspaceManager,
                waitUpTo: 2.0
            ) else {
                error = "ERROR: Surface not ready"
                return
            }

            // Unescape common escape sequences
            // Note: \n is converted to \r for terminal (Enter key sends \r)
            let unescaped = text
                .replacingOccurrences(of: "\\n", with: "\r")
                .replacingOccurrences(of: "\\r", with: "\r")
                .replacingOccurrences(of: "\\t", with: "\t")

            for char in unescaped {
                if char.unicodeScalars.count == 1,
                   let scalar = char.unicodeScalars.first,
                   handleControlScalar(scalar, surface: surface) {
                    continue
                }
                sendTextEvent(surface: surface, text: String(char))
            }
            success = true
        }
        if let error { return error }
        return success ? "OK" : "ERROR: Failed to send input"
    }

    func sendSocketText(_ text: String, surface: ghostty_surface_t) {
        let chunks = Self.socketTextChunks(text)
#if DEBUG
        let startedAt = ProcessInfo.processInfo.systemUptime
#endif
        for chunk in chunks {
            switch chunk {
            case .text(let value):
                sendTextEvent(surface: surface, text: value)
            case .control(let scalar):
                _ = handleControlScalar(scalar, surface: surface)
            }
        }
#if DEBUG
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0
        if elapsedMs >= 8 || chunks.count > 1 {
            dlog(
                "socket.send_text.inject chars=\(text.count) chunks=\(chunks.count) ms=\(String(format: "%.2f", elapsedMs))"
            )
        }
#endif
    }

    func sendInputToWorkspace(_ args: String) -> String {
        guard let workspaceManager else { return "ERROR: TabManager not available" }
        let parts = args.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return "ERROR: Usage: send_workspace <workspace_id> <text>" }

        let workspaceArg = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let text = parts[1]
        guard let workspaceId = UUID(uuidString: workspaceArg) else {
            return "ERROR: Invalid workspace ID"
        }

        var success = false
        var error: String?
        v2MainSync {
            guard let targetManager = AppDelegate.shared?.workspaceManagerFor(workspaceId: workspaceId)
                ?? (workspaceManager.workspaces.contains(where: { $0.id == workspaceId }) ? workspaceManager : nil) else {
                error = "ERROR: Workspace not found"
                return
            }
            guard let workspace = targetManager.workspaces.first(where: { $0.id == workspaceId }) else {
                error = "ERROR: Workspace not found"
                return
            }

            guard let terminalPanel = sendableWorkspaceTerminalPanel(in: workspace) else {
                error = "ERROR: No selected terminal in workspace"
                return
            }

            let unescaped = text
                .replacingOccurrences(of: "\\n", with: "\r")
                .replacingOccurrences(of: "\\r", with: "\r")
                .replacingOccurrences(of: "\\t", with: "\t")

            // This DEBUG-only command is used by UI tests to enqueue shell work in an
            // existing workspace. Return once the input is queued on main so a long
            // payload does not hold the control-socket response open in CI.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if let surface = terminalPanel.surface.surface {
                    self.sendSocketText(unescaped, surface: surface)
                } else {
                    terminalPanel.sendText(unescaped)
                    terminalPanel.surface.requestBackgroundSurfaceStartIfNeeded()
                }
            }
            success = true
        }

        if let error { return error }
        return success ? "OK" : "ERROR: Failed to send input"
    }

    private func sendableWorkspaceTerminalPanel(in workspace: Workspace) -> TerminalPanel? {
        func selectedTerminalPanel(in paneId: PaneID) -> TerminalPanel? {
            guard let selectedBonsplitTab = workspace.bonsplitController.selectedTab(inPane: paneId),
                  let panelId = workspace.tabIdFromBonsplitTabId(selectedBonsplitTab.id),
                  let terminalPanel = workspace.panels[panelId] as? TerminalPanel else {
                return nil
            }
            return terminalPanel
        }

        func isSelectedTerminalPanel(_ terminalPanel: TerminalPanel) -> Bool {
            guard let surfaceId = workspace.bonsplitTabIdFromTabId(terminalPanel.id) else {
                return false
            }
            return workspace.bonsplitController.allPaneIds.contains { paneId in
                workspace.bonsplitController.selectedTab(inPane: paneId)?.id == surfaceId
            }
        }

        if let focusedPane = workspace.bonsplitController.focusedPaneId,
           let terminalPanel = selectedTerminalPanel(in: focusedPane) {
            return terminalPanel
        }

        if let rememberedTerminal = workspace.lastRememberedTerminalPanelForConfigInheritance(),
           isSelectedTerminalPanel(rememberedTerminal) {
            return rememberedTerminal
        }

        for paneId in workspace.bonsplitController.allPaneIds {
            if let terminalPanel = selectedTerminalPanel(in: paneId) {
                return terminalPanel
            }
        }

        return nil
    }

    func sendInputToSurface(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }
        let parts = args.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return "ERROR: Usage: send_surface <id|idx> <text>" }

        let target = parts[0]
        let text = parts[1]

        var success = false
        v2MainSync {
            guard let surface = resolveSurface(from: target, workspaceManager: workspaceManager) else { return }

            let unescaped = text
                .replacingOccurrences(of: "\\n", with: "\r")
                .replacingOccurrences(of: "\\r", with: "\r")
                .replacingOccurrences(of: "\\t", with: "\t")

            for char in unescaped {
                if char.unicodeScalars.count == 1,
                   let scalar = char.unicodeScalars.first,
                   handleControlScalar(scalar, surface: surface) {
                    continue
                }
                sendTextEvent(surface: surface, text: String(char))
            }
            success = true
        }

        return success ? "OK" : "ERROR: Failed to send input"
    }

    func sendKey(_ keyName: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        var success = false
        var error: String?
        v2MainSync {
            guard let selectedId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == selectedId }),
                  let terminalPanel = workspace.focusedTerminalPanel else {
                error = "ERROR: No focused terminal"
                return
            }

            guard let surface = resolveTerminalSurface(
                from: terminalPanel.id.uuidString,
                workspaceManager: workspaceManager,
                waitUpTo: 2.0
            ) else {
                error = "ERROR: Surface not ready"
                return
            }

            success = sendNamedKey(surface, keyName: keyName, stillLive: { [weak terminalPanel] in terminalPanel?.surface.surface })
        }
        if let error { return error }
        return success ? "OK" : "ERROR: Unknown key '\(keyName)'"
    }

    func sendKeyToSurface(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }
        let parts = args.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return "ERROR: Usage: send_key_surface <id|idx> <key>" }

        let target = parts[0]
        let keyName = parts[1]

        var success = false
        var error: String?
        v2MainSync {
            guard let terminalPanel = resolveTerminalPanel(from: target, workspaceManager: workspaceManager) else {
                error = "ERROR: Surface not found"
                return
            }
            guard let surface = resolveTerminalSurface(from: target, workspaceManager: workspaceManager, waitUpTo: 2.0) else {
                error = "ERROR: Surface not ready"
                return
            }
            success = sendNamedKey(surface, keyName: keyName, stillLive: { [weak terminalPanel] in terminalPanel?.surface.surface })
        }

        if let error { return error }
        return success ? "OK" : "ERROR: Unknown key '\(keyName)'"
    }

    // MARK: - Browser Panel Commands

    func openBrowser(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !PanelLinkTarget.isLink(trimmed) else {
            PanelLinkActivation.log(target: trimmed, origin: "socket", activation: "refused", result: "direct_load_refused")
            return "ERROR: operator_activation_required: \(PanelLinkNotice.activation.text)"
        }
        let url: URL? = trimmed.isEmpty ? nil : URL(string: trimmed)

        var result = "ERROR: Failed to create browser panel"
        let focus = socketCommandAllowsInAppFocusMutations()
        let creatorPanelId = SocketCommandContext.current?.callerPanelId
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }),
                  let focusedPanelId = workspace.focusedPanelId else {
                return
            }

            if let browserPanelId = PanelLineage.shared.withCreator(creatorPanelId, operation: {
                workspace.newBrowserSplit(
                    from: focusedPanelId,
                    orientation: .horizontal,
                    url: url,
                    focus: focus
                )?.id
            }) {
                result = "OK \(browserPanelId.uuidString)"
            }
        }
        return result
    }

    /// C11-726: a linked machine's page viewer is display only here as on
    /// v2: no v1 verb navigates, goes back or forward in, or reloads it.
    static func v1ShowViewerRefusal(_ panel: BrowserPanel) -> String? {
        if panel.operatorOnly != nil { return "ERROR: " + OperatorOnlyBrowser.refusalMessage }
        guard panel.showViewer?.origin.isRemote == true else { return nil }
        return "ERROR: " + String(localized: "show.error.displayOnly",
            defaultValue: "This panel shows content for the operator and is display only. Use c11 show to refresh it, or open your own browser panel to test.")
    }

    func navigateBrowser(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let parts = args.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return "ERROR: Usage: navigate <panel_id> <url>" }

        let panelArg = parts[0]
        let urlStr = parts[1]

        var result = "ERROR: Panel not found or not a browser"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }),
                  let panelId = UUID(uuidString: panelArg),
                  let browserPanel = workspace.browserPanel(for: panelId) else {
                return
            }
            if let refusal = Self.v1ShowViewerRefusal(browserPanel) {
                result = refusal
                return
            }

            browserPanel.navigateSmart(urlStr)
            result = "OK"
        }
        return result
    }

    func browserBack(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let panelArg = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !panelArg.isEmpty else { return "ERROR: Usage: browser_back <panel_id>" }

        var result = "ERROR: Panel not found or not a browser"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }),
                  let panelId = UUID(uuidString: panelArg),
                  let browserPanel = workspace.browserPanel(for: panelId) else {
                return
            }
            if let refusal = Self.v1ShowViewerRefusal(browserPanel) {
                result = refusal
                return
            }

            browserPanel.goBack()
            result = "OK"
        }
        return result
    }

    func browserForward(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let panelArg = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !panelArg.isEmpty else { return "ERROR: Usage: browser_forward <panel_id>" }

        var result = "ERROR: Panel not found or not a browser"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }),
                  let panelId = UUID(uuidString: panelArg),
                  let browserPanel = workspace.browserPanel(for: panelId) else {
                return
            }
            if let refusal = Self.v1ShowViewerRefusal(browserPanel) {
                result = refusal
                return
            }

            browserPanel.goForward()
            result = "OK"
        }
        return result
    }

    func browserReload(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let panelArg = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !panelArg.isEmpty else { return "ERROR: Usage: browser_reload <panel_id>" }

        var result = "ERROR: Panel not found or not a browser"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }),
                  let panelId = UUID(uuidString: panelArg),
                  let browserPanel = workspace.browserPanel(for: panelId) else {
                return
            }
            if let refusal = Self.v1ShowViewerRefusal(browserPanel) {
                result = refusal
                return
            }

            browserPanel.reload()
            result = "OK"
        }
        return result
    }

    func getUrl(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let panelArg = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !panelArg.isEmpty else { return "ERROR: Usage: get_url <panel_id>" }

        var result = "ERROR: Panel not found or not a browser"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }),
                  let panelId = UUID(uuidString: panelArg),
                  let browserPanel = workspace.browserPanel(for: panelId) else {
                return
            }

            result = browserPanel.currentURL?.absoluteString ?? ""
        }
        return result
    }

    func focusWebView(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let panelArg = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !panelArg.isEmpty else { return "ERROR: Usage: focus_webview <panel_id>" }

        var result = "ERROR: Panel not found or not a browser"
        v2MainSync {
            let target = UUID(uuidString: panelArg).flatMap { id in
                AppDelegate.shared?.locateSurface(surfaceId: id).flatMap { location in
                    location.workspaceManager.workspaces.first { $0.id == location.workspaceId }
                }
            } ?? workspaceManager.selectedWorkspace
            guard let workspace = target,
                  let panelId = UUID(uuidString: panelArg),
                  let browserPanel = workspace.browserPanel(for: panelId) else {
                return
            }
            if browserPanel.operatorOnly != nil {
                result = "ERROR: " + OperatorOnlyBrowser.refusalMessage
                return
            }
            let manager = workspace.owningWorkspaceManager ?? workspaceManager
            if manager.selectedWorkspaceId != workspace.id {
                manager.selectWorkspace(workspace)
                guard manager.selectedWorkspaceId == workspace.id else { return }
            }

            // Programmatic WebView focus should win over stale omnibar focus state, especially
            // after workspace switches where the blank-page omnibar auto-focus can re-trigger.
            browserPanel.endSuppressWebViewFocusForAddressBar()
            browserPanel.clearWebViewFocusSuppression()
            NotificationCenter.default.post(name: .browserDidBlurAddressBar, object: panelId)

            // Prevent omnibar auto-focus from immediately stealing first responder back.
            browserPanel.suppressOmnibarAutofocus(for: 1.5)

            let webView = browserPanel.webView
            guard let window = webView.window else {
                result = "ERROR: WebView is not in a window"
                return
            }
            guard !webView.isHiddenOrHasHiddenAncestor else {
                result = "ERROR: WebView is hidden"
                return
            }

            window.makeFirstResponder(webView)
            if Self.responderChainContains(window.firstResponder, target: webView) {
                // Some focus churn paths (workspace handoff / omnibar blur) can race this call.
                // Reassert on the next runloop if another responder steals focus immediately.
                DispatchQueue.main.async { [weak window, weak webView] in
                    guard let window, let webView else { return }
                    guard webView.window === window else { return }
                    if !Self.responderChainContains(window.firstResponder, target: webView) {
                        window.makeFirstResponder(webView)
                    }
                }
                result = "OK"
            } else {
                result = "ERROR: Focus did not move into web view"
            }
        }
        return result
    }

    func isWebViewFocused(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let panelArg = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !panelArg.isEmpty else { return "ERROR: Usage: is_webview_focused <panel_id>" }

        var result = "ERROR: Panel not found or not a browser"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }),
                  let panelId = UUID(uuidString: panelArg),
                  let browserPanel = workspace.browserPanel(for: panelId) else {
                return
            }

            let webView = browserPanel.webView
            guard let window = webView.window else {
                result = "false"
                return
            }
            result = Self.responderChainContains(window.firstResponder, target: webView) ? "true" : "false"
        }
        return result
    }

    // MARK: - Bonsplit Pane Commands

    func listPanes() -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        var result = ""
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                result = "ERROR: No tab selected"
                return
            }

            let paneIds = workspace.bonsplitController.allPaneIds
            let focusedPaneId = workspace.bonsplitController.focusedPaneId

            let lines = paneIds.enumerated().map { index, paneId in
                let selected = paneId == focusedPaneId ? "*" : " "
                let bonsplitTabCount = workspace.bonsplitController.tabs(inPane: paneId).count
                return "\(selected) \(index): \(paneId) [\(bonsplitTabCount) tabs]"
            }
            result = lines.isEmpty ? "No panes" : lines.joined(separator: "\n")
        }
        return result
    }

    func listPaneSurfaces(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        var result = ""
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                result = "ERROR: No tab selected"
                return
            }

            // Parse --pane=<pane-id|index> argument (UUID preferred).
            var paneArg: String?
            for part in args.split(separator: " ") {
                if part.hasPrefix("--pane=") {
                    paneArg = String(part.dropFirst(7))
                    break
                }
            }

            let paneIds = workspace.bonsplitController.allPaneIds
            var targetPaneId: PaneID? = workspace.bonsplitController.focusedPaneId
            if let paneArg {
                if let uuid = UUID(uuidString: paneArg),
                   let paneId = paneIds.first(where: { $0.id == uuid }) {
                    targetPaneId = paneId
                } else if let index = Int(paneArg), index >= 0, index < paneIds.count {
                    targetPaneId = paneIds[index]
                } else {
                    result = "ERROR: Pane not found"
                    return
                }
            }

            guard let paneId = targetPaneId else {
                result = "ERROR: No pane to list tabs from"
                return
            }

            let bonsplitTabs = workspace.bonsplitController.tabs(inPane: paneId)
            let selectedBonsplitTab = workspace.bonsplitController.selectedTab(inPane: paneId)

            let lines = bonsplitTabs.enumerated().map { index, bonsplitTab in
                let selected = bonsplitTab.id == selectedBonsplitTab?.id ? "*" : " "
                let panelId = workspace.tabIdFromBonsplitTabId(bonsplitTab.id)
                let panelIdStr = panelId?.uuidString ?? "unknown"
                return "\(selected) \(index): \(bonsplitTab.title) [panel:\(panelIdStr)]"
            }
            result = lines.isEmpty ? "No tabs in pane" : lines.joined(separator: "\n")
        }
        return result
    }

    func focusPane(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let paneArg = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !paneArg.isEmpty else { return "ERROR: Usage: focus_pane <pane_id>" }

        var result = "ERROR: Pane not found"
        v2MainSync {
            let target = UUID(uuidString: paneArg).flatMap { id in
                workspaceManager.workspaces.first { $0.bonsplitController.allPaneIds.contains { $0.id == id } }
            } ?? workspaceManager.selectedWorkspace
            guard let workspace = target else {
                return
            }

            let paneIds = workspace.bonsplitController.allPaneIds

            // Try UUID first, then fall back to index
            if let uuid = UUID(uuidString: paneArg),
               let paneId = paneIds.first(where: { $0.id == uuid }) {
                workspace.bonsplitController.focusPane(paneId)
                result = "OK"
            } else if let index = Int(paneArg), index >= 0, index < paneIds.count {
                workspace.bonsplitController.focusPane(paneIds[index])
                result = "OK"
            }
        }
        return result
    }

	    func focusSurfaceByPanel(_ args: String) -> String {
	        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let workspaceArg = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !workspaceArg.isEmpty else { return "ERROR: Usage: focus_surface_by_panel <panel_id>" }

        var result = "ERROR: Panel not found"
        v2MainSync {
            let target = UUID(uuidString: workspaceArg).flatMap { id in
                AppDelegate.shared?.locateSurface(surfaceId: id).flatMap { location in
                    location.workspaceManager.workspaces.first { $0.id == location.workspaceId }
                }
            } ?? workspaceManager.selectedWorkspace
            guard let workspace = target else {
                return
            }

            // Focus by panel UUID (our stable surface handle). This must also move AppKit
            // first responder into the terminal view to ensure typing routes correctly.
            if let panelUUID = UUID(uuidString: workspaceArg),
               workspace.panels[panelUUID] != nil,
               workspace.bonsplitTabIdFromTabId(panelUUID) != nil {
                (workspace.owningWorkspaceManager ?? workspaceManager).focusSurface(workspaceId: workspace.id, surfaceId: panelUUID)
                result = "OK"
            }
        }
	        return result
	    }
	
    /// Legacy carriers name a workspace directly, without switching the
    /// controller's active manager or the owning window's selection.
    private func legacyWorkspaceTarget(workspaceId: UUID?) -> (workspaceManager: WorkspaceManager, workspace: Workspace)? {
        let manager: WorkspaceManager?
        if let workspaceId {
            manager = AppDelegate.shared?.workspaceManagerFor(workspaceId: workspaceId)
        } else {
            manager = workspaceManager
        }
        guard let manager,
              let targetId = workspaceId ?? manager.selectedWorkspaceId,
              let workspace = manager.workspaces.first(where: { $0.id == targetId }) else {
            return nil
        }
        return (manager, workspace)
    }

	    func dragSurfaceToSplit(_ args: String) -> String {
            let parsed = parseOptions(args)
            let scopedWorkspaceId: UUID?
            if let raw = parsed.options["workspace"] {
                guard let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    return String(localized: "socket.workspace.invalid", defaultValue: "ERROR: Invalid workspace id.")
                }
                scopedWorkspaceId = id
            } else {
                scopedWorkspaceId = nil
                guard workspaceManager != nil else { return "ERROR: TabManager not available" }
            }
	        let parts = parsed.positional
	        guard parts.count >= 2 else { return "ERROR: Usage: drag_surface_to_split <id|idx> <left|right|up|down>" }
	
	        let surfaceArg = parts[0]
	        let directionArg = parts[1]
	        guard let direction = parseSplitDirection(directionArg) else {
	            return "ERROR: Invalid direction. Use left, right, up, or down."
	        }
	
	        let orientation: SplitOrientation = direction.isHorizontal ? .horizontal : .vertical
	        let insertFirst = (direction == .left || direction == .up)
	
	        var result = "ERROR: Failed to move surface"
	        guard v2MainSyncWithDeadline({
	            guard let target = self.legacyWorkspaceTarget(workspaceId: scopedWorkspaceId) else {
                    result = scopedWorkspaceId != nil
                        ? String(localized: "socket.workspace.not_found", defaultValue: "ERROR: Workspace not found.")
                        : "ERROR: No tab selected"
	                return
	            }
                let workspace = target.workspace
	
	            guard let panelId = self.resolveSurfaceId(from: surfaceArg, workspace: workspace),
	                  workspace.bonsplitTabIdFromTabId(panelId) != nil else {
	                result = "ERROR: Surface not found"
	                return
	            }
	
	            guard let newPaneId = workspace.movePanelToSplitPreservingFocus(
                    panelId,
	                orientation: orientation,
	                insertFirst: insertFirst
	            ) else {
	                result = "ERROR: Failed to split pane"
	                return
	            }
	
	            result = "OK \(newPaneId.id.uuidString)"
	        }) != nil else {
	            return "ERROR: main thread did not respond within deadline"
	        }
	        return result
	    }
	
    func newPane(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        // Parse arguments: --type=terminal|browser --direction=left|right|up|down --url=...
        var panelType: PanelType = .terminal
        var direction: SplitDirection = .right
        var url: URL? = nil
        var invalidDirection = false

        let parts = args.split(separator: " ")
        for part in parts {
            let partStr = String(part)
            if partStr.hasPrefix("--type=") {
                let typeStr = String(partStr.dropFirst(7))
                panelType = typeStr == "browser" ? .browser : .terminal
            } else if partStr.hasPrefix("--direction=") {
                let dirStr = String(partStr.dropFirst(12))
                if let parsed = parseSplitDirection(dirStr) {
                    direction = parsed
                } else {
                    invalidDirection = true
                }
            } else if partStr.hasPrefix("--url=") {
                let urlStr = String(partStr.dropFirst(6))
                url = URL(string: urlStr)
            }
        }

        if invalidDirection {
            return "ERROR: Invalid direction. Use left, right, up, or down."
        }

        if !PanelTypeAvailability.isEnabled(panelType) {
            return "ERROR: \(PanelTypeAvailability.disabledMessage(for: panelType))"
        }

        let orientation = direction.orientation
        let insertFirst = direction.insertFirst

        var result = "ERROR: Failed to create pane"
        let focus = socketCommandAllowsInAppFocusMutations()
        let creatorPanelId = SocketCommandContext.current?.callerPanelId
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }),
                  let focusedPanelId = workspace.focusedPanelId else {
                return
            }

            let newPanelId: UUID?
            newPanelId = PanelLineage.shared.withCreator(creatorPanelId) {
                if panelType == .browser {
                    return workspace.newBrowserSplit(
                        from: focusedPanelId,
                        orientation: orientation,
                        insertFirst: insertFirst,
                        url: url,
                        focus: focus
                    )?.id
                }
                return workspace.newTerminalSplit(
                    from: focusedPanelId,
                    orientation: orientation,
                    insertFirst: insertFirst,
                    focus: focus,
                    machine: .inherit
                )?.id
            }

            if let id = newPanelId {
                result = "OK \(id.uuidString)"
            }
        }
        return result
    }

    // MARK: - Option Parsing (sidebar metadata commands)

    /// The same tokens the relay's sidebar reservation check reads
    /// (C11H-360): one tokenizer for the handler and the check.
    private func tokenizeArgs(_ args: String) -> [String] {
        Self.tokenizeArgsStatic(args)
    }

    private func parseOptions(_ args: String) -> (positional: [String], options: [String: String]) {
        Self.walkOptions(tokenizeArgs(args), stopAtDashes: true)
    }

    private func parseOptionsNoStop(_ args: String) -> (positional: [String], options: [String: String]) {
        Self.walkOptions(tokenizeArgs(args), stopAtDashes: false)
    }

    /// v1 sidebar commands whose handler reads options past a `--`
    /// (`upsertSidebarMetadata`, through `parseOptionsNoStop`); every other
    /// sidebar handler stops at it (`parseOptions`). The relay's reservation
    /// check (C11H-360) reads a relayed line the same way.
    nonisolated static let v1OptionsReadPastDashes: Set<String> = ["set_status", "report_meta"]

    /// The one option walker the v1 sidebar handlers read their arguments
    /// with. `stopAtDashes`: after a `--` every token is positional
    /// (`parseOptions`); otherwise a `--` is skipped and options keep being
    /// read (`parseOptionsNoStop`). `--key=value`, or `--key value` when the
    /// next token is not an option; a later option replaces an earlier one.
    nonisolated static func walkOptions(_ tokens: [String], stopAtDashes: Bool) -> (positional: [String], options: [String: String]) {
        guard !tokens.isEmpty else { return ([], [:]) }

        var positional: [String] = []
        var options: [String: String] = [:]
        var stopParsingOptions = false
        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            if stopParsingOptions {
                positional.append(token)
            } else if token == "--" {
                if stopAtDashes { stopParsingOptions = true }
            } else if token.hasPrefix("--") {
                if let eqIndex = token.firstIndex(of: "=") {
                    let key = String(token[token.index(token.startIndex, offsetBy: 2)..<eqIndex])
                    let value = String(token[token.index(after: eqIndex)...])
                    options[key] = value
                } else {
                    let key = String(token.dropFirst(2))
                    if i + 1 < tokens.count && !tokens[i + 1].hasPrefix("--") {
                        options[key] = tokens[i + 1]
                        i += 1
                    } else {
                        options[key] = ""
                    }
                }
            } else {
                positional.append(token)
            }
            i += 1
        }
        return (positional, options)
    }

    /// Reject v1 sidebar-metadata calls that must not fall back to the selected
    /// workspace when the caller omits its `--tab` target. Writes were covered
    /// by C11-165; C11-251 adds clear/list/state commands. The CLI resolves
    /// `--workspace` / workspace environment context to `--tab=<id>` before
    /// reaching this check. Returns a v1 `ERROR:` string, or nil to proceed.
    private func v1RejectMissingTabRef(_ args: String) -> String? {
        let options = parseOptions(args).options
        guard let r = SocketPanelRefValidator.rejection(
            params: options.mapValues { $0 as Any },
            targetKeys: ["tab"],
            requiredAnyOf: ["tab"]
        ) else { return nil }
        return "ERROR: \(r.code): \(r.message)"
    }

    private func resolveWorkspaceForReport(_ args: String) -> Workspace? {
        guard let workspaceManager else { return nil }
        let parsed = parseOptions(args)
        if let workspaceArg = parsed.options["tab"], !workspaceArg.isEmpty {
            if let workspace = resolveWorkspace(from: workspaceArg, workspaceManager: workspaceManager) {
                return workspace
            }
            // The tab may belong to a different window — search all contexts.
            if let uuid = UUID(uuidString: workspaceArg.trimmingCharacters(in: .whitespacesAndNewlines)),
               let otherManager = AppDelegate.shared?.workspaceManagerFor(workspaceId: uuid) {
                return otherManager.workspaces.first(where: { $0.id == uuid })
            }
            return nil
        }
        guard let selectedId = workspaceManager.selectedWorkspaceId else { return nil }
        return workspaceManager.workspaces.first(where: { $0.id == selectedId })
    }

    private func resolveWorkspaceIdForSidebarMutation(
        reportArgs: String,
        options: [String: String]
    ) -> (workspaceId: UUID?, error: String?) {
        var workspaceId: UUID?
        // C11-499: a report that names its panel follows it to the workspace it
        // is in now. Its shell, or a hook's session map, may record the one it
        // started in.
        let panelId = normalizedOptionValue(options["panel"] ?? options["surface"]).flatMap(UUID.init(uuidString:))
        v2MainSync {
            workspaceId = workspaceFollowingPanel(panelId, named: resolveWorkspaceForReport(reportArgs))?.id
        }
        if let workspaceId {
            return (workspaceId, nil)
        }
        let error = options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
        return (nil, error)
    }

    func workspaceForSidebarMutation(id: UUID) -> Workspace? {
        if let workspace = workspaceManager?.workspaces.first(where: { $0.id == id }) {
            return workspace
        }
        if let otherManager = AppDelegate.shared?.workspaceManagerFor(workspaceId: id) {
            return otherManager.workspaces.first(where: { $0.id == id })
        }
        return nil
    }

    private func parseSidebarMetadataFormat(_ raw: String) -> SidebarMetadataFormat? {
        switch raw.lowercased() {
        case "plain":
            return .plain
        case "markdown", "md":
            return .markdown
        default:
            return nil
        }
    }

    private func normalizedOptionValue(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func schedulePanelMetadataMutation(
        args: String,
        options: [String: String],
        missingPanelUsage: String,
        mutation: @escaping (Workspace, UUID) -> Void
    ) -> String {
        let rawPanelArg = options["panel"] ?? options["surface"]
        let surfaceIdFromOptions: UUID?
        if let rawPanelArg {
            if rawPanelArg.isEmpty {
                return "ERROR: Missing panel id — usage: \(missingPanelUsage)"
            }
            guard let surfaceId = UUID(uuidString: rawPanelArg) else {
                return "ERROR: Invalid panel id '\(rawPanelArg)'"
            }
            surfaceIdFromOptions = surfaceId
        } else {
            surfaceIdFromOptions = nil
        }

        if let workspaceArg = options["tab"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !workspaceArg.isEmpty,
           UUID(uuidString: workspaceArg) == nil,
           Int(workspaceArg) == nil {
            return "ERROR: Tab not found"
        }

        if let scope = Self.explicitSocketScope(options: options) {
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      let workspace = self.workspaceForSidebarMutation(id: scope.workspaceId) else {
                    return
                }
                let validSurfaceIds = Set(workspace.panels.keys)
                workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)
                guard validSurfaceIds.contains(scope.panelId) else { return }
                mutation(workspace, scope.panelId)
            }
            return "OK"
        }

        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let workspace = self.resolveWorkspaceForReport(args) else {
                return
            }
            let validSurfaceIds = Set(workspace.panels.keys)
            workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)
            guard let surfaceId = surfaceIdFromOptions ?? workspace.focusedPanelId else { return }
            guard validSurfaceIds.contains(surfaceId) else { return }
            mutation(workspace, surfaceId)
        }
        return "OK"
    }

    private func upsertSidebarMetadata(_ args: String, missingError: String) -> String {
        guard workspaceManager != nil else { return "ERROR: TabManager not available" }
        let parsed = parseOptionsNoStop(args)
        guard parsed.positional.count >= 2 else { return missingError }

        let key = parsed.positional[0]
        let value = parsed.positional[1...].joined(separator: " ")
        let icon = normalizedOptionValue(parsed.options["icon"])
        let color = normalizedOptionValue(parsed.options["color"])

        let formatRaw = normalizedOptionValue(parsed.options["format"]) ?? SidebarMetadataFormat.plain.rawValue
        guard let format = parseSidebarMetadataFormat(formatRaw) else {
            return "ERROR: Invalid metadata format '\(formatRaw)' — use: plain, markdown"
        }

        let priority: Int
        if let rawPriority = normalizedOptionValue(parsed.options["priority"]) {
            guard let parsedPriority = Int(rawPriority) else {
                return "ERROR: Invalid metadata priority '\(rawPriority)' — must be an integer"
            }
            priority = max(-9999, min(9999, parsedPriority))
        } else {
            priority = 0
        }

        let parsedURL: URL?
        if let rawURL = normalizedOptionValue(parsed.options["url"] ?? parsed.options["link"]) {
            guard let candidate = URL(string: rawURL),
                  let scheme = candidate.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                return "ERROR: Invalid metadata URL '\(rawURL)' — expected http(s) URL"
            }
            parsedURL = candidate
        } else {
            parsedURL = nil
        }

        let workspaceResolution = resolveWorkspaceIdForSidebarMutation(reportArgs: args, options: parsed.options)
        guard let targetWorkspaceId = workspaceResolution.workspaceId else {
            return workspaceResolution.error ?? "ERROR: No tab selected"
        }

        let pidValue: pid_t? = {
            if let rawPid = normalizedOptionValue(parsed.options["pid"]),
               let p = Int32(rawPid), p > 0 {
                return p
            }
            return nil
        }()

        // C11-171: explicit surface ref (uuid, resolved by the CLI) for the
        // canonical-store mirror. Falls back to the tab's focused surface.
        let explicitSurfaceId: UUID? = normalizedOptionValue(parsed.options["surface"] ?? parsed.options["panel"])
            .flatMap { UUID(uuidString: $0) }
        let mirrorKey = Self.sidebarStatusCanonicalMirrorKey(key)

        DispatchQueue.main.async { [weak self] in
            guard let self, let workspace = self.workspaceForSidebarMutation(id: targetWorkspaceId) else { return }
            // C11-171: mirror canonical keys into the evented surface store so a
            // last-updated `ts` is recorded and `status` changes emit
            // `metadata.changed`. `setInternal` runs on the store's own serial
            // queue (no main.sync); non-canonical display chips are skipped.
            if let mirrorKey,
               let surfaceId = Self.sidebarMirrorSurface(workspace: workspace, explicit: explicitSurfaceId) {
                PanelMetadataStore.shared.setInternal(
                    workspaceId: workspace.id,
                    surfaceId: surfaceId,
                    key: mirrorKey,
                    value: value,
                    source: .explicit
                )
            }
            guard Self.shouldReplaceStatusEntry(
                current: workspace.statusEntries[key],
                key: key,
                value: value,
                icon: icon,
                color: color,
                url: parsedURL,
                priority: priority,
                format: format
            ) else {
                // C11-162 (MAJOR-1): an identical re-report means the agent is
                // still alive and re-asserting this status. Refresh the freshness
                // clock (last-*reported* time) without otherwise rebuilding the
                // entry, so sidebar decay measures *silence* — not time-since-
                // value-change — and a live agent that heartbeats an unchanged
                // status never false-decays into the derived pill. The canonical
                // metadata_sources `ts` deliberately stays "last changed"; only
                // this visible sidebar entry tracks "last reported".
                // C11H-238: the reported time is kept at once (display order and
                // socket reads use it) and published to the views coalesced,
                // within `Workspace.statusHeartbeatFlushDelay`.
                workspace.noteStatusHeartbeat(key: key)
                // Still update PID tracking even if the status display hasn't changed.
                if let pidValue {
                    workspace.registerAgentPID(pidValue, key: key, panelId: explicitSurfaceId)
                }
                return
            }
            workspace.statusEntries[key] = SidebarStatusEntry(
                key: key,
                value: value,
                icon: icon,
                color: color,
                url: parsedURL,
                priority: priority,
                format: format,
                timestamp: Date()
            )
            if let pidValue {
                workspace.registerAgentPID(pidValue, key: key, panelId: explicitSurfaceId)
            }
        }
        return "OK"
    }

    private func clearSidebarMetadata(_ args: String, usage: String) -> String {
        let parsed = parseOptions(args)
        guard let key = parsed.positional.first, parsed.positional.count == 1 else {
            return "ERROR: Missing metadata key — usage: \(usage)"
        }

        let panelId = normalizedOptionValue(parsed.options["panel"] ?? parsed.options["surface"])
            .flatMap(UUID.init(uuidString:))
        var result = "OK"
        v2MainSync {
            guard let workspace = workspaceFollowingPanel(panelId, named: resolveWorkspaceForReport(args)) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }
            if workspace.statusEntries.removeValue(forKey: key) == nil {
                result = "OK (key not found)"
            }
            workspace.removeAgentPID(key: key)
        }
        return result
    }

    /// Register an agent PID for stale-session detection without setting a visible status entry.
    /// Usage: set_agent_pid <key> <pid> [--tab=<workspace>] [--panel=<tab>]
    func setAgentPID(_ args: String) -> String {
        let parsed = parseOptions(args)
        guard parsed.positional.count >= 2,
              let pid = Int32(parsed.positional[1]), pid > 0 else {
            return "ERROR: Usage: set_agent_pid <key> <pid> [--tab=<id>]"
        }
        let key = parsed.positional[0]
        let workspaceResolution = resolveWorkspaceIdForSidebarMutation(reportArgs: args, options: parsed.options)
        guard let targetWorkspaceId = workspaceResolution.workspaceId else {
            return workspaceResolution.error ?? "ERROR: No tab selected"
        }
        let explicitSurfaceId = normalizedOptionValue(parsed.options["panel"] ?? parsed.options["surface"])
            .flatMap { UUID(uuidString: $0) }
        DispatchQueue.main.async { [weak self] in
            guard let self, let workspace = self.workspaceForSidebarMutation(id: targetWorkspaceId) else { return }
            workspace.registerAgentPID(pid, key: key, panelId: explicitSurfaceId)
        }
        return "OK"
    }

    /// Unregister an agent PID. Usage: clear_agent_pid <key> [--tab=<id>]
    func clearAgentPID(_ args: String) -> String {
        let parsed = parseOptions(args)
        guard let key = parsed.positional.first else {
            return "ERROR: Usage: clear_agent_pid <key> [--tab=<id>]"
        }
        // Resolve tab ID synchronously before dispatching to avoid
        // racing against selection changes on the main queue.
        let workspaceResolution = resolveWorkspaceIdForSidebarMutation(reportArgs: args, options: parsed.options)
        guard let targetWorkspaceId = workspaceResolution.workspaceId else {
            return workspaceResolution.error ?? "ERROR: No tab selected"
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, let workspace = self.workspaceForSidebarMutation(id: targetWorkspaceId) else { return }
            workspace.removeAgentPID(key: key)
        }
        return "OK"
    }

    private func sidebarMetadataLine(_ entry: SidebarStatusEntry) -> String {
        var line = "\(entry.key)=\(entry.value)"
        if let icon = entry.icon { line += " icon=\(icon)" }
        if let color = entry.color { line += " color=\(color)" }
        if let url = entry.url { line += " url=\(url.absoluteString)" }
        if entry.priority != 0 { line += " priority=\(entry.priority)" }
        if entry.format != .plain { line += " format=\(entry.format.rawValue)" }
        return line
    }

    private func listSidebarMetadata(_ args: String, emptyMessage: String) -> String {
        var result = ""
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = "ERROR: Tab not found"
                return
            }
            let entries = workspace.sidebarStatusEntriesInDisplayOrder()
            if entries.isEmpty {
                result = emptyMessage
                return
            }
            result = entries.map(sidebarMetadataLine).joined(separator: "\n")
        }
        return result
    }

    func setStatus(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        return upsertSidebarMetadata(
            args,
            missingError: "ERROR: Missing status key or value — usage: set_status <key> <value> [--icon=X] [--color=#hex] [--url=X] [--priority=N] [--format=plain|markdown] [--tab=X]"
        )
    }

    func reportMeta(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        return upsertSidebarMetadata(
            args,
            missingError: "ERROR: Missing metadata key or value — usage: report_meta <key> <value> [--icon=X] [--color=#hex] [--url=X] [--priority=N] [--format=plain|markdown] [--tab=X]"
        )
    }

    func clearStatus(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        return clearSidebarMetadata(args, usage: "clear_status <key> [--tab=X]")
    }

    func clearMeta(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        return clearSidebarMetadata(args, usage: "clear_meta <key> [--tab=X]")
    }

    func listStatus(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        return listSidebarMetadata(args, emptyMessage: "No status entries")
    }

    func listMeta(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        return listSidebarMetadata(args, emptyMessage: "No metadata entries")
    }

    private func splitMetadataBlockArgs(_ args: String) -> (optionsPart: String, markdownPart: String?) {
        guard let separatorRange = args.range(of: " -- ") else {
            return (args, nil)
        }
        let optionsPart = String(args[..<separatorRange.lowerBound])
        let markdownPart = String(args[separatorRange.upperBound...])
        return (optionsPart, markdownPart)
    }

    private func sidebarMetadataBlockLine(_ block: SidebarMetadataBlock) -> String {
        var line = "\(block.key)=\(block.markdown.replacingOccurrences(of: "\n", with: "\\n"))"
        if block.priority != 0 { line += " priority=\(block.priority)" }
        return line
    }

    func reportMetaBlock(_ args: String) -> String {
        guard workspaceManager != nil else { return "ERROR: TabManager not available" }

        let parts = splitMetadataBlockArgs(args)
        if let reject = v1RejectMissingTabRef(parts.optionsPart) { return reject }
        let parsed = parseOptionsNoStop(parts.optionsPart)
        guard let key = parsed.positional.first, !key.isEmpty else {
            return "ERROR: Missing metadata block key — usage: report_meta_block <key> [--priority=N] [--tab=X] -- <markdown>"
        }

        let markdown: String
        if let raw = parts.markdownPart {
            markdown = raw
        } else if parsed.positional.count >= 2 {
            markdown = parsed.positional.dropFirst().joined(separator: " ")
        } else {
            return "ERROR: Missing metadata markdown — usage: report_meta_block <key> [--priority=N] [--tab=X] -- <markdown>"
        }

        let normalizedMarkdown = markdown
            .replacingOccurrences(of: "\\r\\n", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\t", with: "\t")

        let trimmedMarkdown = normalizedMarkdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedMarkdown.isEmpty else {
            return "ERROR: Missing metadata markdown — usage: report_meta_block <key> [--priority=N] [--tab=X] -- <markdown>"
        }

        let priority: Int
        if let rawPriority = normalizedOptionValue(parsed.options["priority"]) {
            guard let parsedPriority = Int(rawPriority) else {
                return "ERROR: Invalid metadata block priority '\(rawPriority)' — must be an integer"
            }
            priority = max(-9999, min(9999, parsedPriority))
        } else {
            priority = 0
        }

        let workspaceResolution = resolveWorkspaceIdForSidebarMutation(reportArgs: parts.optionsPart, options: parsed.options)
        guard let targetWorkspaceId = workspaceResolution.workspaceId else {
            return workspaceResolution.error ?? "ERROR: No tab selected"
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, let workspace = self.workspaceForSidebarMutation(id: targetWorkspaceId) else { return }
            guard Self.shouldReplaceMetadataBlock(
                current: workspace.metadataBlocks[key],
                key: key,
                markdown: normalizedMarkdown,
                priority: priority
            ) else {
                return
            }
            workspace.metadataBlocks[key] = SidebarMetadataBlock(
                key: key,
                markdown: normalizedMarkdown,
                priority: priority,
                timestamp: Date()
            )
        }
        return "OK"
    }

    func clearMetaBlock(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        let parsed = parseOptions(args)
        guard let key = parsed.positional.first, parsed.positional.count == 1 else {
            return "ERROR: Missing metadata block key — usage: clear_meta_block <key> [--tab=X]"
        }

        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }
            if workspace.metadataBlocks.removeValue(forKey: key) == nil {
                result = "OK (key not found)"
            }
        }
        return result
    }

    func listMetaBlocks(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        var result = ""
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = "ERROR: Tab not found"
                return
            }
            let blocks = workspace.sidebarMetadataBlocksInDisplayOrder()
            if blocks.isEmpty {
                result = "No metadata blocks"
                return
            }
            result = blocks.map(sidebarMetadataBlockLine).joined(separator: "\n")
        }
        return result
    }

    func appendLog(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        let parsed = parseOptions(args)
        guard !parsed.positional.isEmpty else {
            return "ERROR: Missing message — usage: log [--level=X] [--source=X] [--tab=X] -- <message>"
        }
        let message = parsed.positional.joined(separator: " ")
        let levelStr = parsed.options["level"] ?? "info"
        guard let level = SidebarLogLevel(rawValue: levelStr) else {
            return "ERROR: Unknown log level '\(levelStr)' — use: info, progress, success, warning, error"
        }
        let source = parsed.options["source"]

        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }
            GraphChurnMeter.note(.logWrite)
            workspace.logEntries.append(SidebarLogEntry(message: message, level: level, source: source, timestamp: Date()))
            let configuredLimit = UserDefaults.standard.object(forKey: "sidebarMaxLogEntries") as? Int ?? 50
            let limit = max(1, min(500, configuredLimit))
            if workspace.logEntries.count > limit {
                workspace.logEntries.removeFirst(workspace.logEntries.count - limit)
            }
        }
        return result
    }

    func clearLog(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = "ERROR: Tab not found"
                return
            }
            workspace.logEntries.removeAll()
        }
        return result
    }

    func listLog(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        let parsed = parseOptions(args)
        var limit: Int?
        if let limitStr = parsed.options["limit"] {
            if limitStr.isEmpty {
                return "ERROR: Missing limit value — usage: list_log [--limit=N] [--tab=X]"
            }
            guard let parsedLimit = Int(limitStr), parsedLimit >= 0 else {
                return "ERROR: Invalid limit '\(limitStr)' — must be >= 0"
            }
            limit = parsedLimit
        }

        var result = ""
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }
            if workspace.logEntries.isEmpty {
                result = "No log entries"
                return
            }
            let entries: [SidebarLogEntry]
            if let limit {
                entries = Array(workspace.logEntries.suffix(limit))
            } else {
                entries = workspace.logEntries
            }
            result = entries.map { entry in
                var line = "[\(entry.level.rawValue)] \(entry.message)"
                if let source = entry.source, !source.isEmpty {
                    line = "[\(source)] \(line)"
                }
                return line
            }.joined(separator: "\n")
        }
        return result
    }

    func setProgress(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        let parsed = parseOptions(args)
        guard let first = parsed.positional.first else {
            return "ERROR: Missing progress value — usage: set_progress <0.0-1.0> [--label=X] [--tab=X]"
        }
        guard let value = Double(first), value.isFinite else {
            return "ERROR: Invalid progress value '\(first)' — must be 0.0 to 1.0"
        }
        let clamped = min(1.0, max(0.0, value))
        let label = parsed.options["label"]
        // C11-171: explicit surface ref (uuid, resolved by the CLI) for the
        // canonical-store mirror; falls back to the tab's focused surface.
        let explicitSurfaceId: UUID? = normalizedOptionValue(parsed.options["surface"] ?? parsed.options["panel"])
            .flatMap { UUID(uuidString: $0) }

        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }
            GraphChurnMeter.note(.progressWrite)
            workspace.progress = SidebarProgressState(value: clamped, label: label)
            // C11-171: mirror `progress` into the evented surface store so
            // `get_metadata` sees a last-updated `ts` (TEL-1). No event fires —
            // `progress` is deliberately excluded from the event stream for
            // flood-control (EventEmitter.canonicalMetadataEventKeys).
            if let surfaceId = Self.sidebarMirrorSurface(workspace: workspace, explicit: explicitSurfaceId) {
                PanelMetadataStore.shared.setInternal(
                    workspaceId: workspace.id,
                    surfaceId: surfaceId,
                    key: MetadataKey.progress,
                    value: clamped,
                    source: .explicit
                )
            }
        }
        return result
    }

    func clearProgress(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = "ERROR: Tab not found"
                return
            }
            workspace.progress = nil
        }
        return result
    }

    func reportGitBranch(_ args: String) -> String {
        let parsed = parseOptions(args)
        guard let branch = parsed.positional.first else {
            return "ERROR: Missing branch name — usage: report_git_branch <branch> [--status=dirty] [--tab=X]"
        }
        let isDirty = parsed.options["status"]?.lowercased() == "dirty"

        // Shell integration always includes explicit workspace/panel IDs.
        // Keep this telemetry path off-main so wake/main-thread stalls don't
        // block socket handlers and starve subsequent branch updates.
        if let scope = Self.explicitSocketScope(options: parsed.options) {
            DispatchQueue.main.async {
                guard let workspaceManager = AppDelegate.shared?.workspaceManagerFor(workspaceId: scope.workspaceId),
                      let workspace = workspaceManager.workspaces.first(where: { $0.id == scope.workspaceId }) else {
                    return
                }
                let validSurfaceIds = Set(workspace.panels.keys)
                workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)
                guard validSurfaceIds.contains(scope.panelId) else { return }
                workspaceManager.updateSurfaceGitBranch(
                    workspaceId: scope.workspaceId,
                    surfaceId: scope.panelId,
                    branch: branch,
                    isDirty: isDirty
                )
            }
            return "OK"
        }

        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }
            workspace.gitBranch = SidebarGitBranchState(branch: branch, isDirty: isDirty)
        }
        return result
    }

    func clearGitBranch(_ args: String) -> String {
        let parsed = parseOptions(args)

        // Shell integration always includes explicit workspace/panel IDs.
        // Keep this telemetry path off-main so wake/main-thread stalls don't
        // block socket handlers and starve subsequent branch updates.
        if let scope = Self.explicitSocketScope(options: parsed.options) {
            DispatchQueue.main.async {
                guard let workspaceManager = AppDelegate.shared?.workspaceManagerFor(workspaceId: scope.workspaceId),
                      let workspace = workspaceManager.workspaces.first(where: { $0.id == scope.workspaceId }) else {
                    return
                }
                let validSurfaceIds = Set(workspace.panels.keys)
                workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)
                guard validSurfaceIds.contains(scope.panelId) else { return }
                workspaceManager.clearSurfaceGitBranch(workspaceId: scope.workspaceId, surfaceId: scope.panelId)
            }
            return "OK"
        }
        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = "ERROR: Tab not found"
                return
            }
            workspace.gitBranch = nil
        }
        return result
    }

    func reportPullRequest(_ args: String) -> String {
        let parsed = parseOptions(args)
        guard parsed.positional.count >= 2 else {
            return "ERROR: Missing pull request number or URL — usage: report_pr <number> <url> [--label=PR] [--state=open|merged|closed] [--branch=<name>] [--checks=pass|fail|pending] [--tab=X] [--panel=Y]"
        }

        let rawNumber = parsed.positional[0].trimmingCharacters(in: .whitespacesAndNewlines)
        let numberToken = rawNumber.hasPrefix("#") ? String(rawNumber.dropFirst()) : rawNumber
        guard let number = Int(numberToken), number > 0 else {
            return "ERROR: Invalid pull request number '\(rawNumber)'"
        }

        let rawURL = parsed.positional[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return "ERROR: Invalid pull request URL '\(rawURL)'"
        }

        let statusRaw = (parsed.options["state"] ?? "open").lowercased()
        guard let status = SidebarPullRequestStatus(rawValue: statusRaw) else {
            return "ERROR: Invalid pull request state '\(statusRaw)' — use: open, merged, closed"
        }
        let branch = normalizedOptionValue(parsed.options["branch"])

        let checks: SidebarPullRequestChecksStatus?
        if let rawChecks = normalizedOptionValue(parsed.options["checks"]) {
            guard let parsedChecks = SidebarPullRequestChecksStatus(rawValue: rawChecks.lowercased()) else {
                return "ERROR: Invalid pull request checks '\(rawChecks)' — use: pass, fail, pending"
            }
            checks = parsedChecks
        } else {
            checks = nil
        }

        let labelRaw = normalizedOptionValue(parsed.options["label"]) ?? "PR"
        guard !labelRaw.isEmpty else {
            return "ERROR: Invalid review label — usage: report_pr <number> <url> [--label=PR] [--state=open|merged|closed] [--branch=<name>] [--checks=pass|fail|pending] [--tab=X] [--panel=Y]"
        }
        let label = String(labelRaw.prefix(16))

        // Shell integration provides explicit workspace/panel UUIDs for browser metadata.
        // Keep this telemetry path off-main so SwiftUI render passes can't deadlock the socket handler.
        return schedulePanelMetadataMutation(
            args: args,
            options: parsed.options,
            missingPanelUsage: "report_pr <number> <url> [--label=PR] [--state=open|merged|closed] [--branch=<name>] [--checks=pass|fail|pending] [--tab=X] [--panel=Y]"
        ) { workspace, surfaceId in
            guard Self.shouldReplacePullRequest(
                current: workspace.panelPullRequests[surfaceId],
                number: number,
                label: label,
                url: url,
                status: status,
                branch: branch,
                checks: checks
            ) else {
                return
            }

            workspace.updatePanelPullRequest(
                panelId: surfaceId,
                number: number,
                label: label,
                url: url,
                status: status,
                branch: branch,
                checks: checks
            )
        }
    }

    func clearPullRequest(_ args: String) -> String {
        let parsed = parseOptions(args)
        return schedulePanelMetadataMutation(
            args: args,
            options: parsed.options,
            missingPanelUsage: "clear_pr [--tab=X] [--panel=Y]"
        ) { workspace, surfaceId in
            workspace.clearPanelPullRequest(panelId: surfaceId)
        }
    }

    func reportPorts(_ args: String) -> String {
        let parsed = parseOptions(args)
        guard !parsed.positional.isEmpty else {
            return "ERROR: Missing ports — usage: report_ports <port1> [port2...] [--tab=X] [--panel=Y]"
        }
        var ports: [Int] = []
        for portStr in parsed.positional {
            guard let port = Int(portStr), port > 0, port <= 65535 else {
                return "ERROR: Invalid port '\(portStr)' — must be 1-65535"
            }
            ports.append(port)
        }

        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }

            let validSurfaceIds = Set(workspace.panels.keys)
            workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)

            let panelArg = parsed.options["panel"] ?? parsed.options["surface"]
            let surfaceId: UUID
            if let panelArg {
                if panelArg.isEmpty {
                    result = "ERROR: Missing panel id — usage: report_ports <port1> [port2...] [--tab=X] [--panel=Y]"
                    return
                }
                guard let parsedId = UUID(uuidString: panelArg) else {
                    result = "ERROR: Invalid panel id '\(panelArg)'"
                    return
                }
                surfaceId = parsedId
            } else {
                guard let focused = workspace.focusedPanelId else {
                    result = "ERROR: Missing panel id (no focused surface)"
                    return
                }
                surfaceId = focused
            }

            guard validSurfaceIds.contains(surfaceId) else {
                result = "ERROR: Panel not found '\(surfaceId.uuidString)'"
                return
            }

            workspace.panelListeningPorts[surfaceId] = ports
            workspace.recomputeListeningPorts()
        }
        return result
    }

    func reportPwd(_ args: String) -> String {
        guard let workspaceManager else { return "ERROR: TabManager not available" }
        let parsed = parseOptions(args)
        guard !parsed.positional.isEmpty else {
            return "ERROR: Missing path — usage: report_pwd <path> [--tab=X] [--panel=Y]"
        }

        let directory = parsed.positional.joined(separator: " ")
        if let scope = Self.explicitSocketScope(options: parsed.options) {
            DispatchQueue.main.async {
                guard let workspaceManager = AppDelegate.shared?.workspaceManagerFor(workspaceId: scope.workspaceId),
                      let workspace = workspaceManager.workspaces.first(where: { $0.id == scope.workspaceId }) else {
                    return
                }
                let validSurfaceIds = Set(workspace.panels.keys)
                workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)
                guard validSurfaceIds.contains(scope.panelId) else { return }
                workspaceManager.updateSurfaceDirectory(workspaceId: scope.workspaceId, surfaceId: scope.panelId, directory: directory)
            }
            return "OK"
        }
        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }

            let validSurfaceIds = Set(workspace.panels.keys)
            workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)

            let panelArg = parsed.options["panel"] ?? parsed.options["surface"]
            let surfaceId: UUID
            if let panelArg {
                if panelArg.isEmpty {
                    result = "ERROR: Missing panel id — usage: report_pwd <path> [--tab=X] [--panel=Y]"
                    return
                }
                guard let parsedId = UUID(uuidString: panelArg) else {
                    result = "ERROR: Invalid panel id '\(panelArg)'"
                    return
                }
                surfaceId = parsedId
            } else {
                guard let focused = workspace.focusedPanelId else {
                    result = "ERROR: Missing panel id (no focused surface)"
                    return
                }
                surfaceId = focused
            }

            guard validSurfaceIds.contains(surfaceId) else {
                result = "ERROR: Panel not found '\(surfaceId.uuidString)'"
                return
            }

            workspaceManager.updateSurfaceDirectory(workspaceId: workspace.id, surfaceId: surfaceId, directory: directory)
        }
        return result
    }

    func reportShellState(_ args: String) -> String {
        let parsed = parseOptions(args)
        guard let rawState = parsed.positional.first, !rawState.isEmpty else {
            return "ERROR: Missing shell state — usage: report_shell_state <prompt|running> [--tab=X] [--panel=Y]"
        }
        guard let state = Self.parseReportedShellActivityState(rawState) else {
            return "ERROR: Invalid shell state '\(rawState)' — expected prompt or running"
        }

        if let scope = Self.explicitSocketScope(options: parsed.options) {
            // C11-171: the workspace comes from the PANEL, not from `--tab`.
            Self.dispatchShellActivityReport(scope: scope, state: state,
                                             kickAgent: parsed.options["agent-kick"] == "1")
            return "OK"
        }

        guard let workspaceManager else { return "ERROR: TabManager not available" }

        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }

            let validSurfaceIds = Set(workspace.panels.keys)
            workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)

            let panelArg = parsed.options["panel"] ?? parsed.options["surface"]
            let surfaceId: UUID
            if let panelArg {
                if panelArg.isEmpty {
                    result = "ERROR: Missing panel id — usage: report_shell_state <prompt|running> [--tab=X] [--panel=Y]"
                    return
                }
                guard let parsedId = UUID(uuidString: panelArg) else {
                    result = "ERROR: Invalid panel id '\(panelArg)'"
                    return
                }
                surfaceId = parsedId
            } else {
                guard let focused = workspace.focusedPanelId else {
                    result = "ERROR: Missing panel id (no focused surface)"
                    return
                }
                surfaceId = focused
            }

            guard validSurfaceIds.contains(surfaceId) else {
                result = "ERROR: Panel not found '\(surfaceId.uuidString)'"
                return
            }

            workspaceManager.updateSurfaceShellActivity(workspaceId: workspace.id, surfaceId: surfaceId, state: state)
        }
        return result
    }

    func reportAgentActivity(_ args: String) -> String {
        let parsed = parseOptions(args)
        guard let rawActivity = parsed.positional.first, !rawActivity.isEmpty else {
            return "ERROR: Missing agent activity — usage: report_agent_activity <working|idle> [--tab=X] [--panel=Y]"
        }
        guard let activity = Self.parseReportedAgentActivity(rawActivity) else {
            return "ERROR: Invalid agent activity '\(rawActivity)' — expected working or idle"
        }

        if let scope = Self.explicitSocketScope(options: parsed.options) {
            DispatchQueue.main.async {
                guard let app = AppDelegate.shared else { return }
                guard let target = Self.resolveShellActivityTarget(
                    panelId: scope.panelId,
                    workspaceForPanel: { panel in
                        app.workspaceContainingPanel(
                            panelId: panel,
                            preferredWorkspaceId: scope.workspaceId
                        )?.workspace.id
                    }
                ) else { return }
                PanelLivenessDeriver.onAgentLifecycleChanged(
                    surfaceId: target.panelId,
                    workspaceId: target.workspaceId,
                    activity: activity,
                    source: Self.reportedAgentLifecycleSource(parsed.options),
                    agentPid: Self.reportedAgentPID(parsed.options)
                )
            }
            return "OK"
        }

        guard workspaceManager != nil else { return "ERROR: TabManager not available" }

        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }
            let panelArg = parsed.options["panel"] ?? parsed.options["surface"]
            let surfaceId: UUID
            if let panelArg {
                guard let parsedId = UUID(uuidString: panelArg), workspace.panels[parsedId] != nil else {
                    result = "ERROR: Panel not found '\(panelArg)'"
                    return
                }
                surfaceId = parsedId
            } else if let focused = workspace.focusedPanelId {
                surfaceId = focused
            } else {
                result = "ERROR: Missing panel id (no focused surface)"
                return
            }
            PanelLivenessDeriver.onAgentLifecycleChanged(
                surfaceId: surfaceId,
                workspaceId: workspace.id,
                activity: activity,
                source: Self.reportedAgentLifecycleSource(parsed.options),
                agentPid: Self.reportedAgentPID(parsed.options)
            )
        }
        return result
    }

    func clearPorts(_ args: String) -> String {
        let parsed = parseOptions(args)
        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }

            let validSurfaceIds = Set(workspace.panels.keys)
            workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)

            let panelArg = parsed.options["panel"] ?? parsed.options["surface"]
            if let panelArg {
                if panelArg.isEmpty {
                    result = "ERROR: Missing panel id — usage: clear_ports [--tab=X] [--panel=Y]"
                    return
                }
                guard let surfaceId = UUID(uuidString: panelArg) else {
                    result = "ERROR: Invalid panel id '\(panelArg)'"
                    return
                }
                guard validSurfaceIds.contains(surfaceId) else {
                    result = "ERROR: Panel not found '\(surfaceId.uuidString)'"
                    return
                }
                workspace.panelListeningPorts.removeValue(forKey: surfaceId)
            } else {
                workspace.panelListeningPorts.removeAll()
            }
            workspace.recomputeListeningPorts()
        }
        return result
    }

    private func applyReportedTTY(_ ttyName: String, panelId: UUID, preferredWorkspaceId: UUID) {
        // C11-171 (extended to report_tty): resolve the workspace from the
        // PANEL, never from `--tab`. Shell integration sends the surface
        // uuid in `--tab` (a legacy alias — see GhosttyTerminalView env
        // injection), so trusting it makes `tabManagerFor` miss and this
        // registration silently no-op while still returning "OK". That left
        // every wrapper-less agent (grok/opencode/kimi/pi/omp) unclassified
        // and port scanning unregistered for these surfaces. The
        // shell-activity path already resolves panel→workspace this way.
        guard let app = AppDelegate.shared,
              let located = app.workspaceContainingPanel(
                  panelId: panelId,
                  preferredWorkspaceId: preferredWorkspaceId
              ) else {
            return
        }
        let workspace = located.workspace
        let workspaceId = workspace.id
        let validSurfaceIds = Set(workspace.panels.keys)
        workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)
        guard validSurfaceIds.contains(panelId) else { return }
        workspace.noteReportedTTY(panelId: panelId, ttyName: ttyName)
        PortScanner.shared.registerTTY(workspaceId: workspaceId, panelId: panelId, ttyName: ttyName)
        AgentDetector.shared.registerTTY(workspaceId: workspaceId, panelId: panelId, ttyName: ttyName)
        // C11-25 fix DoD #5: install a Sendable PID provider so
        // the per-surface CPU/MEM sampler can attribute usage to
        // the foreground process running on this tty (typically
        // the shell or its most-recently spawned child).
        let capturedTTY = ttyName
        PanelMetricsSampler.shared.setPidProvider(surfaceId: panelId) {
            TerminalPIDResolver.foregroundPID(forTTYName: capturedTTY)
        }
    }

    func reportTTY(_ args: String) -> String {
        let parsed = parseOptions(args)
        guard let ttyName = parsed.positional.first, !ttyName.isEmpty else {
            return "ERROR: Missing tty name — usage: report_tty <tty_name> [--tab=X] [--panel=Y]"
        }

        if let scope = Self.explicitSocketScope(options: parsed.options) {
            DispatchQueue.main.async {
                self.applyReportedTTY(ttyName, panelId: scope.panelId, preferredWorkspaceId: scope.workspaceId)
            }
            return "OK"
        }

        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }

            let panelArg = parsed.options["panel"] ?? parsed.options["surface"]
            let surfaceId: UUID
            if let panelArg {
                if panelArg.isEmpty {
                    result = "ERROR: Missing panel id — usage: report_tty <tty_name> [--tab=X] [--panel=Y]"
                    return
                }
                guard let parsedId = UUID(uuidString: panelArg) else {
                    result = "ERROR: Invalid panel id '\(panelArg)'"
                    return
                }
                surfaceId = parsedId
            } else {
                guard let focused = workspace.focusedPanelId else {
                    result = "ERROR: Missing panel id (no focused surface)"
                    return
                }
                surfaceId = focused
            }

            let validSurfaceIds = Set(workspace.panels.keys)
            guard validSurfaceIds.contains(surfaceId) else {
                result = "ERROR: Panel not found '\(surfaceId.uuidString)'"
                return
            }

            workspace.noteReportedTTY(panelId: surfaceId, ttyName: ttyName)
            PortScanner.shared.registerTTY(workspaceId: workspace.id, panelId: surfaceId, ttyName: ttyName)
            AgentDetector.shared.registerTTY(workspaceId: workspace.id, panelId: surfaceId, ttyName: ttyName)
            // C11-25 fix DoD #5: install a Sendable PID provider so the
            // per-surface CPU/MEM sampler can attribute usage to the
            // foreground process running on this tty.
            let capturedTTY = ttyName
            PanelMetricsSampler.shared.setPidProvider(surfaceId: surfaceId) {
                TerminalPIDResolver.foregroundPID(forTTYName: capturedTTY)
            }
        }
        return result
    }

    func agentKick(_ args: String) -> String {
        let parsed = parseOptions(args)
        if let scope = Self.explicitSocketScope(options: parsed.options) {
            DispatchQueue.main.async {
                // The shells send the panel id in `--tab` (C11-171): find the
                // workspace from the panel, or the kick never lands.
                guard let workspace = Self.shellReportWorkspace(panelId: scope.panelId,
                                                                preferredWorkspaceId: scope.workspaceId) else { return }
                AgentDetector.shared.kick(workspaceId: workspace.id, panelId: scope.panelId)
            }
            return "OK"
        }

        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }

            let panelArg = parsed.options["panel"] ?? parsed.options["surface"]
            let surfaceId: UUID
            if let panelArg {
                if panelArg.isEmpty {
                    result = "ERROR: Missing panel id — usage: agent_kick [--tab=X] [--panel=Y]"
                    return
                }
                guard let parsedId = UUID(uuidString: panelArg) else {
                    result = "ERROR: Invalid panel id '\(panelArg)'"
                    return
                }
                surfaceId = parsedId
            } else {
                guard let focused = workspace.focusedPanelId else {
                    result = "ERROR: Missing panel id (no focused surface)"
                    return
                }
                surfaceId = focused
            }

            AgentDetector.shared.kick(workspaceId: workspace.id, panelId: surfaceId)
        }
        return result
    }

    func portsKick(_ args: String) -> String {
        let parsed = parseOptions(args)
        if let scope = Self.explicitSocketScope(options: parsed.options) {
            DispatchQueue.main.async {
                guard let workspaceManager = AppDelegate.shared?.workspaceManagerFor(workspaceId: scope.workspaceId),
                      let workspace = workspaceManager.workspaces.first(where: { $0.id == scope.workspaceId }) else {
                    return
                }
                let validSurfaceIds = Set(workspace.panels.keys)
                workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)
                guard validSurfaceIds.contains(scope.panelId) else { return }
                PortScanner.shared.kick(workspaceId: scope.workspaceId, panelId: scope.panelId)
            }
            return "OK"
        }

        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = parsed.options["tab"] != nil ? "ERROR: Tab not found" : "ERROR: No tab selected"
                return
            }

            let panelArg = parsed.options["panel"] ?? parsed.options["surface"]
            let surfaceId: UUID
            if let panelArg {
                if panelArg.isEmpty {
                    result = "ERROR: Missing panel id — usage: ports_kick [--tab=X] [--panel=Y]"
                    return
                }
                guard let parsedId = UUID(uuidString: panelArg) else {
                    result = "ERROR: Invalid panel id '\(panelArg)'"
                    return
                }
                surfaceId = parsedId
            } else {
                guard let focused = workspace.focusedPanelId else {
                    result = "ERROR: Missing panel id (no focused surface)"
                    return
                }
                surfaceId = focused
            }

            PortScanner.shared.kick(workspaceId: workspace.id, panelId: surfaceId)
        }
        return result
    }

    func sidebarState(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        var result = ""
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = "ERROR: Tab not found"
                return
            }

            var lines: [String] = []
            lines.append("tab=\(workspace.id.uuidString)")
            lines.append("color=\(workspace.customColor ?? "none")")
            lines.append("cwd=\(workspace.currentDirectory)")

            if let focused = workspace.focusedPanelId,
               let focusedDir = workspace.panelDirectories[focused] {
                lines.append("focused_cwd=\(focusedDir)")
                lines.append("focused_panel=\(focused.uuidString)")
            } else {
                lines.append("focused_cwd=unknown")
                lines.append("focused_panel=unknown")
            }

            if let git = workspace.gitBranch {
                lines.append("git_branch=\(git.branch)\(git.isDirty ? " dirty" : " clean")")
            } else {
                lines.append("git_branch=none")
            }

            if let pr = workspace.sidebarPullRequestsInDisplayOrder().first {
                lines.append("pr=#\(pr.number) \(pr.status.rawValue) \(pr.url.absoluteString)")
                lines.append("pr_label=\(pr.label)")
                lines.append("pr_checks=\(pr.checks?.rawValue ?? "none")")
            } else {
                lines.append("pr=none")
                lines.append("pr_label=none")
                lines.append("pr_checks=none")
            }

            if workspace.listeningPorts.isEmpty {
                lines.append("ports=none")
            } else {
                lines.append("ports=\(workspace.listeningPorts.map(String.init).joined(separator: ","))")
            }

            if let progress = workspace.progress {
                let label = progress.label ?? ""
                lines.append("progress=\(String(format: "%.2f", progress.value)) \(label)".trimmingCharacters(in: .whitespaces))
            } else {
                lines.append("progress=none")
            }

            let statusEntries = workspace.sidebarStatusEntriesInDisplayOrder()
            lines.append("status_count=\(statusEntries.count)")
            for entry in statusEntries {
                lines.append("  \(sidebarMetadataLine(entry))")
            }

            let metadataBlocks = workspace.sidebarMetadataBlocksInDisplayOrder()
            lines.append("meta_block_count=\(metadataBlocks.count)")
            for block in metadataBlocks {
                lines.append("  \(sidebarMetadataBlockLine(block))")
            }

            // M3 — agent_chip block (derived from focused surface's canonical metadata).
            if let focusedId = workspace.focusedPanelId,
               case let (values, sources) = Self.canonicalMetadataSnapshot(
                   workspaceId: workspace.id, surfaceId: focusedId),
               let chip = AgentChipResolver.resolve(
                   focusedSurfaceId: focusedId,
                   metadata: values,
                   sources: sources
               ) {
                lines.append("agent_chip=present")
                lines.append("  terminal_type=\(chip.terminalType)")
                lines.append("  model=\(chip.model ?? "none")")
                lines.append("  model_label=\(chip.modelLabel ?? "none")")
                lines.append("  display_label=\(chip.displayLabel ?? "none")")
                lines.append("  icon_asset=\(chip.iconAsset)")
                lines.append("  source_surface_id=\(chip.sourceSurfaceId.uuidString)")
                lines.append("  source_surface_ref=\(v2Ref(kind: .surface, uuid: chip.sourceSurfaceId))")
                lines.append("  source=\(chip.source ?? "none")")
                lines.append("  terminal_type_source=\(chip.terminalTypeSource ?? "none")")
                lines.append("  model_source=\(chip.modelSource ?? "none")")
            } else {
                lines.append("agent_chip=none")
            }

            // C11H-278: each panel's description and when it was last edited.
            let descriptions = workspace.sidebarDescriptionEntries()
            let now = Date()
            lines.append("description_count=\(descriptions.count)")
            for entry in descriptions {
                let fields = Workspace.descriptionAgeFields(updatedAt: entry.updatedAt, now: now)
                let updatedAt = fields["description_updated_at"] as? String ?? "unknown"
                let age = (fields["description_age_seconds"] as? Int).map(String.init) ?? "unknown"
                let oneLine = entry.description.split(whereSeparator: \.isNewline).joined(separator: " ")
                lines.append("  \(v2Ref(kind: .surface, uuid: entry.panelId)) updated_at=\(updatedAt) age_seconds=\(age) \(oneLine)")
            }

            lines.append("log_count=\(workspace.logEntries.count)")
            for entry in workspace.logEntries.suffix(5) {
                lines.append("  [\(entry.level.rawValue)] \(entry.message)")
            }

            result = lines.joined(separator: "\n")
        }
        return result
    }

    func resetSidebar(_ args: String) -> String {
        if let reject = v1RejectMissingTabRef(args) { return reject }
        var result = "OK"
        v2MainSync {
            guard let workspace = resolveWorkspaceForReport(args) else {
                result = "ERROR: Tab not found"
                return
            }
            workspace.resetSidebarContext(reason: "reset_sidebar")
        }
        return result
    }

    func reloadConfig(_ args: String) -> String {
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let soft: Bool
        switch trimmed {
        case "", "full":
            soft = false
        case "soft":
            soft = true
        default:
            return "ERROR: Usage: reload_config [soft]"
        }

        v2MainSync {
            GhosttyApp.shared.reloadConfiguration(soft: soft, source: "socket.reload_config")
        }
        return soft ? "OK Reloaded config (soft)" : "OK Reloaded config"
    }

    func refreshSurfaces(_ args: String = "") -> String {
        let parsed = parseOptions(args)
        let scopedWorkspaceId: UUID?
        if let raw = parsed.options["workspace"] {
            guard let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                return String(localized: "socket.workspace.invalid", defaultValue: "ERROR: Invalid workspace id.")
            }
            scopedWorkspaceId = id
        } else {
            scopedWorkspaceId = nil
            guard workspaceManager != nil else { return "ERROR: TabManager not available" }
        }

        var refreshedCount = 0
        var scopeError: String?
        v2MainSync {
            guard let target = self.legacyWorkspaceTarget(workspaceId: scopedWorkspaceId) else {
                if scopedWorkspaceId != nil {
                    scopeError = String(localized: "socket.workspace.not_found", defaultValue: "ERROR: Workspace not found.")
                }
                return
            }
            let workspace = target.workspace

            // Force-refresh all terminal panels in current tab
            // (resets cached metrics so the Metal layer drawable resizes correctly)
            for panel in workspace.panels.values {
                if let terminalPanel = panel as? TerminalPanel {
                    terminalPanel.surface.forceRefresh(reason: "terminalController.refreshAllTerminalPanels")
                    refreshedCount += 1
                }
            }
        }
        if let scopeError { return scopeError }
        return "OK Refreshed \(refreshedCount) surfaces"
    }

    private func viewDepth(of view: NSView, maxDepth: Int = 128) -> Int {
        var depth = 0
        var current: NSView? = view
        while let v = current, depth < maxDepth {
            current = v.superview
            depth += 1
        }
        return depth
    }

    private func isPortalHosted(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let v = current {
            if v is WindowTerminalHostView { return true }
            current = v.superview
        }
        return false
    }

    func surfaceHealth(_ workspaceArg: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }
        var result = ""
        v2MainSync {
            guard let workspace = resolveWorkspace(from: workspaceArg, workspaceManager: workspaceManager) else {
                result = "ERROR: Tab not found"
                return
            }
            let panels = orderedPanels(in: workspace)
            let lines = panels.enumerated().map { index, panel -> String in
                let panelId = panel.id.uuidString
                let type = panel.panelType.rawValue
                if let tp = panel as? TerminalPanel {
                    let inWindow = tp.surface.isViewInWindow
                    let portalHosted = isPortalHosted(tp.hostedView)
                    let depth = viewDepth(of: tp.hostedView)
                    return "\(index): \(panelId) type=\(type) in_window=\(inWindow) portal=\(portalHosted) view_depth=\(depth)"
                } else if let bp = panel as? BrowserPanel {
                    let inWindow = bp.webView.window != nil
                    return "\(index): \(panelId) type=\(type) in_window=\(inWindow)"
                } else {
                    return "\(index): \(panelId) type=\(type) in_window=unknown"
                }
            }
            result = lines.isEmpty ? "No surfaces" : lines.joined(separator: "\n")
        }
        return result
    }

    func closeSurface(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)

        var result = "ERROR: Failed to close surface"
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                return
            }

            // Resolve surface ID from argument or use focused
            let surfaceId: UUID?
            if trimmed.isEmpty {
                surfaceId = workspace.focusedPanelId
            } else {
                surfaceId = resolveSurfaceId(from: trimmed, workspace: workspace)
            }

            guard let targetSurfaceId = surfaceId else {
                result = "ERROR: Surface not found"
                return
            }

            // Don't close if it's the only surface
            if workspace.panels.count <= 1 {
                result = "ERROR: Cannot close the last surface"
                return
            }

            guard Self.heldPageRefusal(closing: [targetSurfaceId]) == nil else {
                result = "ERROR: " + OperatorOnlyHold.refusalMessage
                return
            }
            // Socket commands must be non-interactive: bypass close-confirmation gating.
            workspace.closePanel(targetSurfaceId, force: true)
            result = "OK"
        }
        return result
    }

    func newSurface(_ args: String) -> String {
        guard let workspaceManager = workspaceManager else { return "ERROR: TabManager not available" }

        // Parse arguments: --type=terminal|browser --pane=<pane_id> --url=...
        var panelType: PanelType = .terminal
        var paneArg: String? = nil
        var url: URL? = nil

        let parts = args.split(separator: " ")
        for part in parts {
            let partStr = String(part)
            if partStr.hasPrefix("--type=") {
                let typeStr = String(partStr.dropFirst(7))
                panelType = typeStr == "browser" ? .browser : .terminal
            } else if partStr.hasPrefix("--pane=") {
                paneArg = String(partStr.dropFirst(7))
            } else if partStr.hasPrefix("--url=") {
                let urlStr = String(partStr.dropFirst(6))
                url = URL(string: urlStr)
            }
        }

        if !PanelTypeAvailability.isEnabled(panelType) {
            return "ERROR: \(PanelTypeAvailability.disabledMessage(for: panelType))"
        }

        var result = "ERROR: Failed to create tab"
        let focus = socketCommandAllowsInAppFocusMutations()
        let creatorPanelId = SocketCommandContext.current?.callerPanelId
        v2MainSync {
            guard let workspaceId = workspaceManager.selectedWorkspaceId,
                  let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                return
            }

            // Get target pane
            let paneId: PaneID?
            let paneIds = workspace.bonsplitController.allPaneIds
            if let paneArg {
                if let uuid = UUID(uuidString: paneArg) {
                    paneId = paneIds.first(where: { $0.id == uuid })
                } else if let idx = Int(paneArg), idx >= 0, idx < paneIds.count {
                    paneId = paneIds[idx]
                } else {
                    paneId = nil
                }
            } else {
                paneId = workspace.bonsplitController.focusedPaneId
            }

            guard let targetPaneId = paneId else {
                result = "ERROR: Pane not found"
                return
            }

            let newPanelId: UUID?
            newPanelId = PanelLineage.shared.withCreator(creatorPanelId) {
                if panelType == .browser {
                    return workspace.newBrowserSurface(inPane: targetPaneId, url: url, focus: focus)?.id
                }
                return workspace.newTerminalSurface(inPane: targetPaneId, focus: focus)?.id
            }

            if let id = newPanelId {
                result = "OK \(id.uuidString)"
            }
        }
        return result
    }

    // MARK: - C11-14 default-agent socket commands

    /// `default_agent get`                              → prints current default agent type
    /// `default_agent set <type>`                       → sets default
    /// `default_agent launch [--agent <type>] [--pane <id>] [--cwd <path>]` → A-button
    ///     mimic: create a new agent surface in the focused (or named) pane, starting
    ///     in `--cwd`, else the workspace root, else the pane's terminal cwd
    /// `default_agent launch --in-surface <uuid> [--agent <type>] [--cwd <path>]
    ///     [--prompt "text" | --prompt-file <path>]` → launch into an existing
    ///     surface's PTY; c11 composes the launch line and (for non-claude agents)
    ///     delivers the prompt after a fixed post-launch delay.
    func defaultAgentCommand(_ args: String) -> String {
        let allTokens = tokenizeArgs(args)
        guard let sub = allTokens.first else {
            return "ERROR: usage: default_agent {get|set <type>|launch [flags]}"
        }

        switch sub {
        case "get":
            return "OK \(DefaultAgentConfigStore.shared.current.defaultAgent.rawValue)"

        case "set":
            guard allTokens.count == 2, let agent = AgentType(rawValue: allTokens[1]) else {
                let valid = AgentType.allCases.map(\.rawValue).joined(separator: ", ")
                return "ERROR: usage: default_agent set <type> — valid types: \(valid)"
            }
            DefaultAgentConfigStore.shared.setDefaultAgent(agent)
            return "OK \(agent.rawValue)"

        case "launch":
            return defaultAgentLaunch(tokens: Array(allTokens.dropFirst()))

        default:
            return "ERROR: unknown subcommand '\(sub)'. usage: default_agent {get|set|launch}"
        }
    }

    /// Launch-only main snapshots; callers perform all file I/O on their worker.
    private nonisolated func legacyAgentLaunchMainSync<T>(_ body: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated { body() } }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { body() } }
    }

    /// Parses launch flags and dispatches to the A-button or in-surface path.
    nonisolated func defaultAgentLaunch(tokens: [String]) -> String {
        var explicitAgent: AgentType? = nil
        var paneArg: String? = nil
        var inSurfaceArg: String? = nil
        var cwdArg: String? = nil
        var promptArg: String? = nil
        var promptFileArg: String? = nil
        var scopedWorkspaceId: UUID? = nil
        var idx = 0
        while idx < tokens.count {
            let t = tokens[idx]
            if t == "--agent", idx + 1 < tokens.count {
                guard let parsed = AgentType(rawValue: tokens[idx + 1]) else {
                    return "ERROR: unknown agent type: \(tokens[idx + 1])"
                }
                explicitAgent = parsed; idx += 2
            } else if t == "--pane", idx + 1 < tokens.count {
                paneArg = tokens[idx + 1]; idx += 2
            } else if t == "--in-surface", idx + 1 < tokens.count {
                inSurfaceArg = tokens[idx + 1]; idx += 2
            } else if t == "--cwd", idx + 1 < tokens.count {
                cwdArg = tokens[idx + 1]; idx += 2
            } else if t == "--prompt", idx + 1 < tokens.count {
                promptArg = tokens[idx + 1]; idx += 2
            } else if t == "--prompt-file", idx + 1 < tokens.count {
                promptFileArg = tokens[idx + 1]; idx += 2
            } else if t == "--workspace" {
                guard idx + 1 < tokens.count,
                      let id = UUID(uuidString: tokens[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    return String(localized: "socket.workspace.invalid", defaultValue: "ERROR: Invalid workspace id.")
                }
                scopedWorkspaceId = id; idx += 2
            } else {
                return "ERROR: unknown flag '\(t)'"
            }
        }

        if paneArg != nil && inSurfaceArg != nil {
            return "ERROR: --pane and --in-surface are mutually exclusive"
        }
        if promptArg != nil && promptFileArg != nil {
            return "ERROR: --prompt and --prompt-file are mutually exclusive"
        }
        if let scopedWorkspaceId,
           !legacyAgentLaunchMainSync({ self.legacyWorkspaceTarget(workspaceId: scopedWorkspaceId) != nil }) {
            return String(localized: "socket.workspace.not_found", defaultValue: "ERROR: Workspace not found.")
        }

        // Resolve the prompt content (file wins on --prompt-file path).
        let promptText: String? = {
            if let raw = promptArg, !raw.isEmpty { return raw }
            if let path = promptFileArg {
                guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
                    return nil
                }
                return contents
            }
            return nil
        }()
        if promptFileArg != nil && promptText == nil {
            return "ERROR: failed to read --prompt-file: \(promptFileArg ?? "")"
        }

        if let inSurfaceArg {
            // The existing surface owns the effective cwd when --cwd is
            // omitted. Resolve that in-memory context before project-config
            // I/O so lookup origin and the shell that receives the command do
            // not diverge. Never substitute the GUI app process's cwd.
            let targetContext = existingSurfaceLaunchCwd(
                surfaceArg: inSurfaceArg,
                explicitCwd: cwdArg,
                workspaceId: scopedWorkspaceId
            )
            if let error = targetContext.error { return error }

            let userDefault = DefaultAgentConfigStore.shared.current
            let projectConfig = DefaultAgentProjectConfig.findMatch(from: targetContext.cwd)?.config
            let resolved = DefaultAgentResolver.resolve(
                explicitAgent: explicitAgent,
                userDefault: userDefault,
                projectConfig: projectConfig
            )
            guard !resolved.launch.bareCommand.isEmpty else {
                return "ERROR: resolved agent has empty command (configure it in Settings → Default Agent)"
            }
            guard AgentRegistry.shared.manifest(for: resolved.agent)?.launch.accepts(resolved.launch.bareCommand) != false else {
                return "ERROR: " + AgentLaunchPlanError.ambiguousProgramMessage(kind: resolved.agent.rawValue)
            }
            let outcome = launchInExistingSurface(
                surfaceArg: inSurfaceArg,
                agent: resolved.agent,
                bareCommand: resolved.launch.bareCommand,
                cwd: cwdArg,
                prompt: promptText,
                workspaceId: scopedWorkspaceId
            )
            // C11-178 rail-1: record only a successful launch. `--in-surface` is
            // CLI-originated → `.launchAgent`. Re-derive cfg the same way sites 1
            // and 4 do (the composition plan doesn't carry model/effort scalars).
            if !outcome.hasPrefix("ERROR"), let store = AgentLaunchStatsStore.shared {
                let cfg = DefaultAgentResolver.agentConfig(for: resolved.agent, userDefault: userDefault, projectConfig: projectConfig)
                let stats = ResolvedLaunch(harness: resolved.agent.rawValue, model: cfg.model, effort: cfg.effort)
                DispatchQueue.global(qos: .utility).async { store.recordLaunch(stats, source: .launchAgent) }
            }
            return outcome
        } else {
            // A-button mimic: create a new surface in a pane. Prompt args are
            // ignored on this path (the operator's configured initial prompt
            // still flows via launchAgentSurface's file delivery).
            guard let workspaceManager = legacyAgentLaunchMainSync({
                if let scopedWorkspaceId {
                    return self.legacyWorkspaceTarget(workspaceId: scopedWorkspaceId)?.workspaceManager
                }
                return self.workspaceManager
            }) else {
                return scopedWorkspaceId != nil
                    ? String(localized: "socket.workspace.not_found", defaultValue: "ERROR: Workspace not found.")
                    : "ERROR: TabManager not available"
            }
            // An explicit --cwd wins over the workspace root, validated like
            // every other socket cwd so a bad path errors instead of landing
            // somewhere else.
            let explicitCwd: String?
            switch CwdParamResolution.resolve(cwdArg) {
            case .inherit:
                explicitCwd = nil
            case .path(let path):
                explicitCwd = path
            case .invalid(_, let message, _):
                return "ERROR: \(message)"
            }
            var result = "ERROR: Failed to launch agent"
            legacyAgentLaunchMainSync {
                guard let workspaceId = scopedWorkspaceId ?? workspaceManager.selectedWorkspaceId,
                      let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
                    if scopedWorkspaceId != nil {
                        result = String(localized: "socket.workspace.not_found", defaultValue: "ERROR: Workspace not found.")
                    }
                    return
                }
                let paneIds = workspace.bonsplitController.allPaneIds
                let resolvedPane: PaneID?
                if let paneArg {
                    if let uuid = UUID(uuidString: paneArg) {
                        resolvedPane = paneIds.first(where: { $0.id == uuid })
                    } else if let idx = Int(paneArg), idx >= 0, idx < paneIds.count {
                        resolvedPane = paneIds[idx]
                    } else {
                        resolvedPane = nil
                    }
                } else {
                    resolvedPane = workspace.bonsplitController.focusedPaneId
                }
                guard let pane = resolvedPane else {
                    result = "ERROR: Pane not found"
                    return
                }
                // CLI-originated launch → tag `.launchAgent` (not `.aButton`), so
                // the stats rail distinguishes button-clicks from CLI launches.
                let launched = workspace.launchAgentSurface(
                    inPane: pane,
                    explicitAgent: explicitAgent,
                    workingDirectory: explicitCwd,
                    source: .launchAgent
                )
                result = launched
                    ? "OK"
                    : "ERROR: resolved agent has empty command (configure it in Settings → Default Agent)"
            }
            return result
        }
    }

    /// Resolve config lookup provenance for `default-agent launch --in-surface`.
    /// This is deliberately memory-only; project-config filesystem I/O remains
    /// outside the main-thread snapshot.
    private nonisolated func existingSurfaceLaunchCwd(
        surfaceArg: String,
        explicitCwd: String?,
        workspaceId: UUID? = nil
    ) -> (cwd: String?, error: String?) {
        guard let surfaceId = UUID(uuidString: surfaceArg) else {
            return (nil, "ERROR: --in-surface requires a UUID (CLI resolves short refs client-side)")
        }
        guard let workspaceManager = legacyAgentLaunchMainSync({
            if let workspaceId {
                return self.legacyWorkspaceTarget(workspaceId: workspaceId)?.workspaceManager
            }
            return self.workspaceManager
        }) else {
            return (nil, workspaceId != nil
                ? String(localized: "socket.workspace.not_found", defaultValue: "ERROR: Workspace not found.")
                : "ERROR: TabManager not available")
        }

        var foundSurface = false
        var targetSurfaceCwd: String?
        legacyAgentLaunchMainSync {
            for workspace in workspaceManager.workspaces
                where (workspaceId == nil || workspace.id == workspaceId) && workspace.terminalPanel(for: surfaceId) != nil {
                foundSurface = true
                targetSurfaceCwd = workspace.inheritedCwdForAgentLaunch(callerPanelId: surfaceId)
                break
            }
        }
        guard foundSurface else {
            return (nil, "ERROR: surface not found: \(surfaceId.uuidString)")
        }
        let resolution = AgentLaunchWorkingDirectoryResolver.resolveExistingSurface(
            explicitCwd: explicitCwd,
            targetSurfaceCwd: targetSurfaceCwd
        )
        return (resolution.path, nil)
    }

    /// Launch into an existing surface's PTY. Composes `[cd <cwd> && ]<launcher>[ <quoted-prompt>]`,
    /// sends it to the surface, and (for non-claude agents with a prompt) schedules
    /// a delayed sendText to deliver the prompt after the agent has booted.
    ///
    /// Resolution parity with `send` (C11-121): the surface ref is resolved the
    /// same way `v2SurfaceSendText` resolves it. Lifecycle hooks register refs
    /// before creation returns; the refresh below only seeds once. A freshly
    /// split surface whose PTY has not attached
    /// yet is started in the background and waited on (bounded) before the line is
    /// sent. This closes the two C11-121 races: (1) a `new-split` ref that send
    /// resolves but launch did not, and (2) launch erroring/returning a non-truthful
    /// `OK` while the surface's ghostty PTY was still `nil` (`tty: null`). The
    /// success envelope is only returned once the line has actually been delivered
    /// (or durably queued for flush-on-attach via `sendSubmitFormText`).
    private nonisolated func launchInExistingSurface(
        surfaceArg: String,
        agent: AgentType,
        bareCommand: String,
        cwd: String?,
        prompt: String?,
        workspaceId: UUID? = nil
    ) -> String {
        guard let surfaceId = UUID(uuidString: surfaceArg) else {
            return "ERROR: --in-surface requires a UUID (CLI resolves short refs client-side)"
        }
        guard let workspaceManager = legacyAgentLaunchMainSync({
            if let workspaceId {
                return self.legacyWorkspaceTarget(workspaceId: workspaceId)?.workspaceManager
            }
            return self.workspaceManager
        }) else {
            return workspaceId != nil
                ? String(localized: "socket.workspace.not_found", defaultValue: "ERROR: Workspace not found.")
                : "ERROR: TabManager not available"
        }

        let missionTarget: (id: UUID, root: String?, isRemote: Bool)? = legacyAgentLaunchMainSync {
            workspaceManager.workspaces.first {
                (workspaceId == nil || $0.id == workspaceId) && $0.terminalPanel(for: surfaceId) != nil
            }.map { ($0.id, $0.missionRoot, $0.terminalPanel(for: surfaceId)?.hcRemoteTarget != nil) }
        }
        guard let missionTarget else { return "ERROR: surface not found: \(surfaceId.uuidString)" }
        // A terminal on another machine never gets this Mac's mission path (C11H-51).
        let missionContext = WorkspaceMissionLaunchContext.forLaunch(isRemote: missionTarget.isRemote, missionRoot: missionTarget.root)
        let stagedPrompt: LaunchPromptStore.StagedPrompt?
        do {
            if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                stagedPrompt = try LaunchPromptStore.shared.stage(prompt: prompt)
            } else {
                stagedPrompt = nil
            }
        } catch {
            return "ERROR: could not stage the launch prompt"
        }
        let composed = DefaultAgentLaunchComposition.plan(
            agent: agent,
            bareCommand: bareCommand,
            cwd: cwd,
            promptFilePath: stagedPrompt?.url.path
        )

        var result = "ERROR: surface not found: \(surfaceId.uuidString)"
        legacyAgentLaunchMainSync {
            // The startup seed is idempotent; later refs arrive synchronously
            // through lifecycle hooks, including freshly split tabs.
            self.v2RefreshKnownRefs()

            var targetPanel: TerminalPanel?
            for workspace in workspaceManager.workspaces where workspaceId == nil || workspace.id == workspaceId {
                if let panel = workspace.terminalPanel(for: surfaceId) {
                    guard workspace.id == missionTarget.id, workspace.missionRoot == missionTarget.root else {
                        result = "ERROR: " + String(localized: "agentLaunch.missionRootChanged", defaultValue: "Workspace root changed while preparing the launch; retry.")
                        return
                    }
                    targetPanel = panel
                    break
                }
            }
            guard let panel = targetPanel else { return }
            do {
                if let stagedPrompt {
                    try LaunchPromptStore.shared.retain(stagedPrompt, owner: panel.launchPromptOwner)
                }
            } catch {
                result = "ERROR: could not bind the launch prompt to the target tab"
                return
            }

            // A freshly-split or background surface may not have attached its
            // ghostty PTY yet (the `tty: null` symptom). Kick the background
            // surface start so the shell actually boots; sendSubmitFormText
            // queues the line and flushes it on attach, so the OK we return is
            // truthful — the line is durably bound to the surface, not dropped.
            if panel.surface.surface == nil {
                panel.surface.requestBackgroundSurfaceStartIfNeeded()
            }

            // sendSubmitFormText types via ghostty_surface_text (bracketed
            // paste) then dispatches a real synthetic Return outside the paste
            // sequence — required for shell line discipline and TUI raw-mode
            // handlers to execute. Falls back to a flush-time submit if the
            // surface is not yet attached to a window.
            panel.submitLaunchPlan(LaunchPromptDelivery.Plan(
                launchLine: missionContext.command(composed.launchLine), delayedPrompt: composed.delayedPrompt
            )) { [weak workspaceManager, weak panel] in
                guard let workspaceManager, let panel else { return false }
                return workspaceManager.workspaces.contains {
                    (workspaceId == nil || $0.id == workspaceId) && $0.terminalPanel(for: panel.id) === panel
                }
            }
            result = "OK"
        }
        if result.hasPrefix("ERROR"), let stagedPrompt {
            LaunchPromptStore.shared.discard(stagedPrompt)
        }
        return result
    }

    /// `agent_config get <type>`                        → prints JSON: { command, initial_prompt, env_overrides }
    /// `agent_config set <type> [--command "..."] [--initial-prompt "..."] [--env-overrides "KEY=val\nKEY=val"] [--reset]`
    func agentConfigCommand(_ args: String) -> String {
        // Tokenize quoted-args style so multi-word values work.
        let tokens = tokenizeArgs(args)
        guard let sub = tokens.first else {
            return "ERROR: usage: agent_config {get <type>|set <type> [--command \"…\"] [--initial-prompt \"…\"] [--env-overrides \"…\"] [--reset]}"
        }

        switch sub {
        case "get":
            guard tokens.count == 2, let agent = AgentType(rawValue: tokens[1]) else {
                return "ERROR: usage: agent_config get <type>"
            }
            let entry = DefaultAgentConfigStore.shared.current.config(for: agent)
            struct Out: Encodable {
                let command: String
                let initialPrompt: String
                let envOverrides: String
                enum CodingKeys: String, CodingKey {
                    case command, initialPrompt = "initial_prompt", envOverrides = "env_overrides"
                }
            }
            let out = Out(
                command: entry.command,
                initialPrompt: entry.initialPrompt,
                envOverrides: entry.envOverridesText
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            guard let data = try? encoder.encode(out),
                  let json = String(data: data, encoding: .utf8) else {
                return "ERROR: failed to encode config"
            }
            return "OK \(json)"

        case "set":
            guard tokens.count >= 2, let agent = AgentType(rawValue: tokens[1]) else {
                return "ERROR: usage: agent_config set <type> [flags]"
            }
            var newCommand: String? = nil
            var newPrompt: String? = nil
            var newEnv: String? = nil
            var reset = false
            var i = 2
            while i < tokens.count {
                let t = tokens[i]
                if t == "--command", i + 1 < tokens.count {
                    newCommand = tokens[i + 1]; i += 2
                } else if t == "--initial-prompt", i + 1 < tokens.count {
                    newPrompt = tokens[i + 1]; i += 2
                } else if t == "--env-overrides", i + 1 < tokens.count {
                    newEnv = tokens[i + 1]; i += 2
                } else if t == "--reset" {
                    reset = true; i += 1
                } else {
                    return "ERROR: unknown flag '\(t)'"
                }
            }
            if reset {
                DefaultAgentConfigStore.shared.update(agent) { $0 = .factory(for: agent) }
                return "OK reset"
            }
            DefaultAgentConfigStore.shared.update(agent) { entry in
                if let v = newCommand { entry.command = v }
                if let v = newPrompt { entry.initialPrompt = v }
                if let v = newEnv { entry.envOverridesText = v }
            }
            return "OK"

        default:
            return "ERROR: unknown subcommand '\(sub)'. usage: agent_config {get|set}"
        }
    }

    deinit {
        if let browserDownloadObserver {
            NotificationCenter.default.removeObserver(browserDownloadObserver)
        }
        stop()
    }
}

/// C11-576: a lock-protected copy of the minted v2 handle refs, so the socket
/// worker can tell a live ref from a stale one without reading main-actor state.
final class V2KnownRefSet: @unchecked Sendable {
    private let lock = NSLock()
    private var refs: Set<String> = []

    func insert(_ ref: String) {
        lock.lock(); defer { lock.unlock() }
        refs.insert(ref)
    }

    func remove(_ ref: String) {
        lock.lock(); defer { lock.unlock() }
        refs.remove(ref)
    }

    func contains(_ ref: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return refs.contains(ref)
    }
}
