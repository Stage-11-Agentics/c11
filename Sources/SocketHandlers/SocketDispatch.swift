import AppKit
import Carbon.HIToolbox
import CryptoKit
import Foundation
import Bonsplit
import WebKit

private enum AgentLaunchContextSnapshot {
    case success(
        workspaceManager: WorkspaceManager,
        paneId: UUID?,
        workspaceRoot: String?,
        missionRoot: String?,
        workspaceId: UUID?,
        launchingSurfaceCwd: String?
    )
    case failure(TerminalController.V2CallResult)
}

// C11-159: the socket command dispatch, relocated verbatim out of
// TerminalController.swift. Holds the v1 (`processCommand`) and v2
// (`processV2Command`) entry points, the off-main socket-worker fast paths, the
// pure parser helpers, and the v2DispatchExtracted per-domain router. Threading
// tiers are preserved exactly: nonisolated members stay nonisolated (off-main);
// processCommand/processV2Command stay main-actor. Mechanical relocation only.
extension TerminalController {
    nonisolated static func isStartupIndependentV2Method(_ method: String) -> Bool {
        ["system.ping", "system.capabilities", "system.brand", "auth.login"].contains(method)
    }

    /// Gate before worker routing or async acknowledgement. The bundled shells
    /// do not retry their TTY/state reports, so retain those until the graph is
    /// complete; all other graph-dependent callers must retry.
    nonisolated func startupNotReadyResponse(for command: String) -> String? {
        guard !isInitialSessionRestoreReady else { return nil }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if let request = parseV2SocketRequest(trimmed) {
            guard !Self.isStartupIndependentV2Method(request.method) else { return nil }
            return v2Error(id: request.id, code: "not_ready", message: Self.sessionNotReadyMessage)
        }
        guard !trimmed.hasPrefix("{") else { return nil }
        let parts = trimmed.split(separator: " ", maxSplits: 1)
        let head = parts.first.map(String.init)?.lowercased() ?? ""
        guard !["ping", "auth", "help"].contains(head) else { return nil }
        if ["report_tty", "report_shell_state"].contains(head) {
            let args = parts.count > 1 ? String(parts[1]) : ""
            if deferStartupShellReport(command: head, args: args) { return "OK" }
            // Readiness may have completed between the first check and enqueue.
            if isInitialSessionRestoreReady { return nil }
        }
        return "ERROR: not_ready: \(Self.sessionNotReadyMessage)"
    }

    nonisolated func parseV2SocketRequest(_ command: String) -> V2SocketRequest? {
        guard command.hasPrefix("{"),
              let data = command.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data, options: [])) as? [String: Any] else {
            return nil
        }

        let method = (dict["method"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !method.isEmpty else {
            return nil
        }

        // C11-248: resolve old method/param spellings once, here.
        return V2SocketRequest(
            id: dict["id"],
            method: LegacyWireAliases.canonicalMethod(method),
            params: LegacyWireAliases.canonicalParams(dict["params"] as? [String: Any] ?? [:]),
            rawMethod: method,
            legacyRefPrefix: LegacyWireAliases.legacyRefPrefix(
                forRawMethod: method, params: dict["params"] as? [String: Any] ?? [:]
            )
        )
    }

    private nonisolated func socketWorkerV2ResponseIfNeeded(for command: String) -> String? {
        guard let request = parseV2SocketRequest(command),
              Self.executionPolicy(forV2Method: request.method) == .socketWorker else {
            return nil
        }

        if CapabilityFeatures.current.supports(.canonicalRoutingKeys),
           let rejection = LegacyWireAliases.unsupportedRoutingKey(request.params) {
            return v2Error(id: request.id, code: rejection.code, message: rejection.message)
        }
        if let rejection = v2RejectUnresolvableTargetHandles(method: request.method, params: request.params) {
            return v2Error(id: request.id, code: rejection.code, message: rejection.message)
        }

        return withSocketCommandPolicy(commandKey: request.method, isV2: true) {
            socketWorkerV2Response(request)
        }
    }

    nonisolated func socketWorkerV2Response(_ request: V2SocketRequest) -> String {
        // C11-26 review M1: emit the off-main diagnostic at the dispatcher seam
        // so future migrated methods get it for free instead of "we forgot."
        #if DEBUG
        dlog("v2.\(request.method) isMain=\(Thread.isMainThread) tid=\(pthread_mach_thread_np(pthread_self()))")
        #endif

        switch request.method {
        case "workspace.group.set_metadata", "workspace.group.get_metadata", "workspace.group.clear_metadata":
            // Off-main like the workspace object; one bounded main hop finds the group.
            return v2Result(id: request.id, v2WorkspaceGroupMetadata(request.method, params: request.params))
        default: break
        }
        if request.method.hasPrefix("workspace.group.") || request.method == "workspace.reorder_batch" {
            return v2Result(id: request.id, v2WorkspaceGroupCommand(request.method, params: request.params))
        }

        if request.method.hasPrefix("browser."),
           let refusal = Self.showViewerBrowserRefusal(method: request.method, params: request.params) {
            return v2Result(id: request.id, refusal)
        }

        switch request.method {
        case "system.capabilities":
            return v2Ok(id: request.id, result: v2Capabilities())
        case "hc.diagnostics":
            return v2Result(id: request.id, v2HCDiagnostics())
        case "hc.call":
            return v2Result(id: request.id, v2HCCall(params: request.params))
        case "system.fleet":
            return v2FleetWorker(id: request.id, params: request.params)
        case "workspace.set_metadata", "workspace.get_metadata", "workspace.clear_metadata":
            return v2Result(id: request.id, v2WorkspaceMetadata(request.method, params: request.params))
        case "history.list":
            return v2Result(id: request.id, v2HistoryList(params: request.params))
        case "window.resize":
            return v2WindowResizeWorker(id: request.id, params: request.params)
        case "debug.portal.snapshot":
            return v2PortalSnapshotWorker(id: request.id, params: request.params)
        case "conversation.resume":
            return v2Result(id: request.id, v2ConversationResume(params: request.params))
        case "restore.status":
            return v2Result(id: request.id, v2RestoreStatus())
        case "restore.run":
            return v2Result(id: request.id, v2RestoreRun(params: request.params))
        case "conversation.claim":
            return v2Result(id: request.id, v2ConversationClaim(params: request.params))
        case "conversation.push":
            return v2Result(id: request.id, v2ConversationPush(params: request.params))
        case "panel.send_text":
            return v2Result(id: request.id, v2PanelSendText(params: request.params))
        case "panel.send_key":
            return v2Result(id: request.id, v2PanelSendKey(params: request.params))
        case "agent.event.append":
            return v2Result(id: request.id, v2JournalAppend(params: request.params))
        case "mailbox.native.subscribe":
            return v2Error(id: request.id, code: "stream_required", message: String(localized: "mailbox.native.error.streamRequired", defaultValue: "Open a persistent socket stream for native mailbox delivery."))
        case "agent.prompt_cache.report":
            return v2Result(id: request.id, v2PromptCacheReport(params: request.params))
        case "agent.report":
            return v2Result(id: request.id, v2AgentReport(params: request.params))
        case "agents.list":
            return v2Result(id: request.id, v2AgentsList(params: request.params))
        case "journal.clear":
            return v2Result(id: request.id, v2JournalClear(params: request.params))
        case "journal.status":
            return v2Result(id: request.id, v2JournalStatus(params: request.params))
        case "feed.list":
            return v2Result(id: request.id, v2FeedList(params: request.params))
        case "feed.note_display":
            return v2Result(id: request.id, v2FeedNoteDisplay(params: request.params))
        case "feed.answer":
            return v2Result(id: request.id, v2FeedAnswer(params: request.params))
        case "panel.locate":
            return v2Result(id: request.id, v2PanelLocate(params: request.params))
        case "panel.read_selection":
            return v2Result(id: request.id, v2PanelReadSelection(params: request.params))
        case "panel.input_state":
            return v2Result(id: request.id, v2PanelInputState(params: request.params))
        case "panel.retry_input":
            return v2Result(id: request.id, v2PanelRetryInput(params: request.params))
        case "panel.read_text":
            return v2Result(id: request.id, v2PanelReadText(params: request.params))
        case "panel.clear_history":
            return v2Result(id: request.id, v2PanelClearHistory(params: request.params))
        case "panel.end_status":
            return v2Result(id: request.id, v2PanelEndStatus(params: request.params))
        case "agent.launch":
            return v2Result(id: request.id, v2AgentLaunch(params: request.params))
        case "agent.launch_status":
            return v2Result(id: request.id, v2AgentLaunchStatus(params: request.params))
        case "config.launch":
            return v2Result(id: request.id, v2ConfigLaunch(params: request.params))
        case "chaos.draw", "chaos.cast":
            return v2Result(id: request.id, v2Chaos(method: request.method, params: request.params))
        // C11-165 COR-3: off-main handlers that block on a user click / async
        // submission. Each must have a matching entry in socketWorkerV2Methods;
        // a mismatch here would return method_not_found instead of executing.
        case "area.confirm":
            return v2Result(id: request.id, v2PaneConfirm(params: request.params))
        case "feedback.submit":
            return v2Result(id: request.id, v2FeedbackSubmit(params: request.params))
        // C11-180: config reads/mutations run off-main (pure file I/O).
        case "config.list", "config.recent", "config.stats",
             "config.save", "config.edit", "config.rm", "config.reorder", "config.default":
            return v2Result(id: request.id, TerminalController.v2ConfigNonLaunch(method: request.method, params: request.params))
        case "machine.unlink":
            return v2Result(id: request.id, self.v2MachineUnlink(params: request.params))
        case "machine.link_session":
            return v2Result(id: request.id, TerminalController.v2MachineLinkSession())
        // C11H-246: the routine notification dial, a defaults value.
        case "debug.notification.delivered":
            return v2Result(id: request.id, TerminalController.v2DebugDeliveredNotifications())
        case "notification.level.get", "notification.level.set":
            return v2Result(id: request.id, TerminalController.v2NotificationLevel(method: request.method, params: request.params))
        // C11H-319: the three sound channels, defaults values.
        case "notification.sound.get", "notification.sound.set":
            return v2Result(id: request.id, TerminalController.v2NotificationSound(method: request.method, params: request.params))
        case "machine.list", "machine.set", "machine.rm":
            return v2Result(id: request.id, TerminalController.v2MachineRoster(method: request.method, params: request.params))
        case "flag.raise", "flag.lower", "flag.list", "flag.delegate", "flag.undelegate",
             "flag.kind.list", "flag.kind.set", "flag.kind.rm":
            return v2Result(
                id: request.id,
                self.v2FlagWorker(
                    method: request.method,
                    params: request.params,
                    legacyMethod: request.rawMethod
                )
            )
        // C11-217: browser eval/wait and download wait resolve their routing
        // snapshot on main, then wait on this socket worker while each WebKit
        // invocation briefly hops back to main.
        case "browser.eval":
            return v2Result(id: request.id, v2BrowserEval(params: request.params))
        case "browser.wait":
            return v2Result(id: request.id, v2BrowserWait(params: request.params))
        case "browser.download.wait":
            return v2Result(id: request.id, v2BrowserDownloadWait(params: request.params))
        case let method where method.hasPrefix("markdown."):
            return v2Result(id: request.id, v2DispatchMarkdownWorker(method, params: request.params))
        case let method where Self.showWorkerMethods.contains(method):
            return v2Result(id: request.id, v2ShowCommand(method, params: request.params))
        case "browser.profiles.list", "browser.profiles.add", "browser.profiles.rename",
             "browser.profiles.clear", "browser.profiles.delete":
            return v2Result(
                id: request.id,
                v2BrowserProfileCommand(method: request.method, params: request.params)
            )
        case "browser.cookies.clear":
            return v2Result(id: request.id, v2BrowserCookiesClearOffMain(params: request.params))
        case "browser.cookies.get":
            return v2Result(id: request.id, v2BrowserCookiesGet(params: request.params))
        case "browser.cookies.set":
            return v2Result(id: request.id, v2BrowserCookiesSet(params: request.params))
        case "browser.state.save":
            return v2Result(id: request.id, v2BrowserStateSave(params: request.params))
        case "browser.state.load":
            return v2Result(id: request.id, v2BrowserStateLoadOffMain(params: request.params))
        case let method where method.hasPrefix("browser."):
            return v2DispatchBrowserAwaitWorker(method, id: request.id, params: request.params)
        default:
            return v2Error(id: request.id, code: "method_not_found", message: "Unknown method")
        }
    }

    nonisolated func processCommandUsingSocketExecutionPolicy(_ command: String) -> String {
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = parseV2SocketRequest(command)
        let method = request?.method ?? command.split(separator: " ", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
        let context = SocketCommandContext(
            method: method,
            allowsFocus: Self.socketCommandAllowsInAppFocusMutations(commandKey: method, isV2: request != nil),
            callerPanelId: SocketCommandContext.current?.callerPanelId
                ?? (request?.params["caller_panel_id"] as? String
                    ?? request?.params["caller_tab_id"] as? String
                    ?? request?.params["caller_surface_id"] as? String).flatMap(UUID.init(uuidString:)),
            callerTTYDevice: SocketCommandContext.current?.callerTTYDevice,
            callerPID: SocketCommandContext.current?.callerPID,
            hcInventory: SocketCommandContext.current?.hcInventory,
            verifiedHCTerminal: SocketCommandContext.current?.verifiedHCTerminal
        )
        context.relayMachine = SocketCommandContext.current?.relayMachine
        context.relayLink = SocketCommandContext.current?.relayLink
        context.relayReadScope = SocketCommandContext.current?.relayReadScope
        return SocketCommandContext.withContext(context) {
            var response = executeSocketCommand(command)
            if let prefix = request?.legacyRefPrefix {
                response = LegacyWireAliases.echoLegacyRefs(response, prefix: prefix)
            }
            guard let target = context.blockedTarget else { return response }
            if let request {
                return v2Error(id: request.id, code: "workspace_switch_blocked", message: SocketCommandContext.blockedMessage,
                               data: ["target": target.uuidString])
            }
            return "ERROR: workspace_switch_blocked: \(SocketCommandContext.blockedMessage)"
        }
    }

    private nonisolated func executeSocketCommand(_ command: String) -> String {
        if let response = startupNotReadyResponse(for: command) { return response }
        if let response = Self.socketWorkerImmediateV1Response(command) {
            return withSocketCommandPolicy(commandKey: "ping", isV2: false) {
                response
            }
        }

        // The legacy launch parser reads caller files and stages runtime copies.
        // Keep it on the worker; only its target/send snapshots enter main.
        let legacyParts = command.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ", maxSplits: 1).map(String.init)
        if legacyParts.first?.lowercased() == "default_agent", legacyParts.count == 2 {
            let tokens = Self.tokenizeArgsStatic(legacyParts[1])
            if tokens.first == "launch" {
                return withSocketCommandPolicy(commandKey: "default_agent", isV2: false) {
                    defaultAgentLaunch(tokens: Array(tokens.dropFirst()))
                }
            }
        }

        if let response = socketWorkerV2ResponseIfNeeded(for: command) {
            return response
        }

        if let response = socketWorkerV1ResponseIfNeeded(for: command) {
            return response
        }

        if let response = asyncAckResponseIfNeeded(for: command) {
            return response
        }

        if Thread.isMainThread {
            return MainActor.assumeIsolated { self.processCommand(command) }
        }
        let context = SocketCommandContext.current
        return DispatchQueue.main.sync {
            SocketCommandContext.withContext(context) {
                MainActor.assumeIsolated { self.processCommand(command) }
            }
        }
    }

    /// Context-free v1 commands that can answer entirely on the socket worker.
    ///
    /// The bundled agent wrappers use `ping` as a bounded startup gate before
    /// installing their lifecycle hooks. Routing that probe through the main
    /// actor made rapid A-button launches fail open whenever surface creation
    /// kept the UI busy for longer than the wrapper's 750 ms timeout.
    nonisolated static func socketWorkerImmediateV1Response(_ command: String) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("{") else { return nil }
        let head = trimmed.split(separator: " ", maxSplits: 1).first.map(String.init)?.lowercased()
        guard head == "ping" else { return nil }
        return "PONG"
    }

    /// C11-156: ack a fire-and-forget telemetry command off-main and apply its
    /// mutation via `main.async`, instead of blocking a socket-worker thread on
    /// `DispatchQueue.main.sync`. Returns nil for anything not in
    /// `asyncAckV1Commands` (and for v2/JSON requests) so the dispatcher falls
    /// through to its normal path. The existing `@MainActor` handler is reused
    /// verbatim — only the scheduling changes — so behaviour is identical
    /// except that the caller is acked before the mutation lands, which is safe
    /// precisely because these handlers return a bare "OK" the hook discards.
    private nonisolated func asyncAckResponseIfNeeded(for command: String) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("{") else { return nil }
        let head = trimmed.split(separator: " ", maxSplits: 1).first.map(String.init)?.lowercased() ?? ""
        guard Self.asyncAckV1Commands.contains(head) else { return nil }

        let context = SocketCommandContext.current
        DispatchQueue.main.async {
            SocketCommandContext.withContext(context) {
                MainActor.assumeIsolated { _ = self.processCommand(command) }
            }
        }
        return "OK"
    }

    /// v1 worker entry. Parses the command head and args off-main, then routes
    /// telemetry commands with explicit selectors and the C11-217 blocking send
    /// family to their worker variants. Unknown v1 commands fall through to
    /// the existing main-actor path.
    private nonisolated func socketWorkerV1ResponseIfNeeded(for command: String) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("{") else { return nil }
        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        guard !parts.isEmpty else { return nil }
        let head = parts[0].lowercased()
        guard Self.socketWorkerV1Commands.contains(head)
                || Self.socketWorkerBlockingV1Commands.contains(head) else { return nil }
        let args = parts.count > 1 ? parts[1] : ""

        return withSocketCommandPolicy(commandKey: head, isV2: false) {
            socketWorkerV1Response(head: head, args: args)
        }
    }

    /// Dispatch a v1 command to its nonisolated worker variant.
    private nonisolated func socketWorkerV1Response(head: String, args: String) -> String? {
        switch head {
        case "clear_notifications":
            return clearNotificationsWorker(args)
        case "report_pwd":
            return reportPwdWorker(args)
        case "report_shell_state":
            return reportShellStateWorker(args)
        case "report_agent_activity":
            return reportAgentActivityWorker(args)
        case "report_git_branch":
            return reportGitBranchWorker(args)
        case "clear_git_branch":
            return clearGitBranchWorker(args)
        case "ports_kick":
            return portsKickWorker(args)
        case "agent_kick":
            return agentKickWorker(args)
        case "send":
            return performLegacySurfaceSendOffMain(target: nil, missingTargetError: nil, operation: .text(args))
        case "send_key":
            return performLegacySurfaceSendOffMain(target: nil, missingTargetError: nil, operation: .key(args))
        case "send_surface":
            let parts = args.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return "ERROR: Usage: send_surface <id|idx> <text>" }
            return performLegacySurfaceSendOffMain(
                target: parts[0],
                missingTargetError: "ERROR: Failed to send input",
                operation: .text(parts[1])
            )
        case "send_key_surface":
            let parts = args.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return "ERROR: Usage: send_key_surface <id|idx> <key>" }
            return performLegacySurfaceSendOffMain(
                target: parts[0],
                missingTargetError: "ERROR: Surface not found",
                operation: .key(parts[1])
            )
        default:
            return nil
        }
    }

    nonisolated static func tokenizeArgsStatic(_ args: String) -> [String] {
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var tokens: [String] = []
        var current = ""
        var inQuote = false
        var quoteChar: Character = "\""
        var cursor = trimmed.startIndex

        while cursor < trimmed.endIndex {
            let char = trimmed[cursor]
            if inQuote {
                if char == quoteChar {
                    inQuote = false
                    cursor = trimmed.index(after: cursor)
                    continue
                }
                if char == "\\" {
                    let nextIndex = trimmed.index(after: cursor)
                    if nextIndex < trimmed.endIndex {
                        let next = trimmed[nextIndex]
                        switch next {
                        case "n":
                            current.append("\n")
                            cursor = trimmed.index(after: nextIndex)
                            continue
                        case "r":
                            current.append("\r")
                            cursor = trimmed.index(after: nextIndex)
                            continue
                        case "t":
                            current.append("\t")
                            cursor = trimmed.index(after: nextIndex)
                            continue
                        case "\"", "'", "\\":
                            current.append(next)
                            cursor = trimmed.index(after: nextIndex)
                            continue
                        default:
                            break
                        }
                    }
                }
                current.append(char)
                cursor = trimmed.index(after: cursor)
                continue
            }

            if char == "'" || char == "\"" {
                inQuote = true
                quoteChar = char
                cursor = trimmed.index(after: cursor)
                continue
            }

            if char.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
                cursor = trimmed.index(after: cursor)
                continue
            }

            current.append(char)
            cursor = trimmed.index(after: cursor)
        }

        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    nonisolated static func parseOptionsStatic(
        _ args: String
    ) -> (positional: [String], options: [String: String]) {
        let tokens = tokenizeArgsStatic(args)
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
                stopParsingOptions = true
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

    private nonisolated func clearNotificationsWorker(_ args: String) -> String? {
        let parsed = Self.parseOptionsStatic(args)
        guard let rawPanel = parsed.options["panel"] ?? parsed.options["surface"] else {
            // Interactive all/workspace clears retain their synchronous result.
            return nil
        }
        guard let panelId = UUID(uuidString: rawPanel),
              let rawWorkspace = parsed.options["tab"],
              let workspaceId = UUID(uuidString: rawWorkspace),
              parsed.positional.isEmpty else {
            return "ERROR: Scoped clear requires workspace and originating tab UUIDs"
        }
        // Hook-frequency parsing is worker-owned. A missing/stale association
        // is a queued no-op, never a workspace-wide clear or focus fallback.
        // A panel that moved after its shell started follows to its workspace
        // (C11-499).
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self,
                      let workspace = self.workspaceFollowingPanel(
                          panelId, named: self.workspaceForSidebarMutation(id: workspaceId)
                      ),
                      workspace.panels[panelId] != nil else { return }
                TerminalNotificationStore.shared.clearNotifications(forWorkspaceId: workspace.id, surfaceId: panelId)
            }
        }
        return "OK"
    }

    private nonisolated func reportPwdWorker(_ args: String) -> String? {
        let parsed = Self.parseOptionsStatic(args)
        guard !parsed.positional.isEmpty else {
            return "ERROR: Missing path — usage: report_pwd <path> [--tab=X] [--panel=Y]"
        }

        guard let scope = Self.explicitSocketScope(options: parsed.options) else {
            return nil
        }

        // Note: the @MainActor `reportPwd` early-returns "ERROR: TabManager
        // not available" when `self.tabManager` is nil. The worker variant
        // skips that guard intentionally — when `--tab=<uuid>` is provided,
        // we resolve the manager via `AppDelegate.shared?.tabManagerFor(...)`
        // below, which finds the correct manager regardless of the
        // controller's bound `tabManager`. The visible behavioral diff is
        // "ERROR: TabManager not available" → silent async no-op when
        // neither path can resolve a manager. In practice this fires only
        // before the app finishes wiring its TabManager, well before any
        // socket accepts commands.
        let directory = parsed.positional.joined(separator: " ")
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let workspaceManager = AppDelegate.shared?.workspaceManagerFor(workspaceId: scope.workspaceId),
                      let workspace = workspaceManager.workspaces.first(where: { $0.id == scope.workspaceId }) else {
                    return
                }
                let validSurfaceIds = Set(workspace.panels.keys)
                workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)
                guard validSurfaceIds.contains(scope.panelId) else { return }
                workspaceManager.updateSurfaceDirectory(
                    workspaceId: scope.workspaceId,
                    surfaceId: scope.panelId,
                    directory: directory
                )
            }
        }
        return "OK"
    }

    private nonisolated func reportShellStateWorker(_ args: String) -> String? {
        let parsed = Self.parseOptionsStatic(args)
        guard let rawState = parsed.positional.first, !rawState.isEmpty else {
            return "ERROR: Missing shell state — usage: report_shell_state <prompt|running> [--tab=X] [--panel=Y]"
        }
        guard let state = Self.parseReportedShellActivityState(rawState) else {
            return "ERROR: Invalid shell state '\(rawState)' — expected prompt or running"
        }

        guard let scope = Self.explicitSocketScope(options: parsed.options) else {
            return nil
        }

        // C11-171: the workspace comes from the PANEL, not from `--tab`.
        Self.dispatchShellActivityReport(scope: scope, state: state,
                                         kickAgent: parsed.options["agent-kick"] == "1")
        return "OK"
    }

    private nonisolated func reportAgentActivityWorker(_ args: String) -> String? {
        let parsed = Self.parseOptionsStatic(args)
        guard let rawActivity = parsed.positional.first, !rawActivity.isEmpty else {
            return "ERROR: Missing agent activity — usage: report_agent_activity <working|idle> [--tab=X] [--panel=Y]"
        }
        guard let activity = Self.parseReportedAgentActivity(rawActivity) else {
            return "ERROR: Invalid agent activity '\(rawActivity)' — expected working or idle"
        }
        guard let scope = Self.explicitSocketScope(options: parsed.options) else {
            return nil
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let app = AppDelegate.shared else { return }
                guard let target = TerminalController.resolveShellActivityTarget(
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
        }
        return "OK"
    }

    private nonisolated func reportGitBranchWorker(_ args: String) -> String? {
        let parsed = Self.parseOptionsStatic(args)
        guard let branch = parsed.positional.first else {
            return "ERROR: Missing branch name — usage: report_git_branch <branch> [--status=dirty] [--tab=X]"
        }
        let isDirty = parsed.options["status"]?.lowercased() == "dirty"

        guard let scope = Self.explicitSocketScope(options: parsed.options) else {
            return nil
        }

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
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
        }
        return "OK"
    }

    private nonisolated func clearGitBranchWorker(_ args: String) -> String? {
        let parsed = Self.parseOptionsStatic(args)
        guard let scope = Self.explicitSocketScope(options: parsed.options) else {
            return nil
        }

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let workspaceManager = AppDelegate.shared?.workspaceManagerFor(workspaceId: scope.workspaceId),
                      let workspace = workspaceManager.workspaces.first(where: { $0.id == scope.workspaceId }) else {
                    return
                }
                let validSurfaceIds = Set(workspace.panels.keys)
                workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)
                guard validSurfaceIds.contains(scope.panelId) else { return }
                workspaceManager.clearSurfaceGitBranch(
                    workspaceId: scope.workspaceId,
                    surfaceId: scope.panelId
                )
            }
        }
        return "OK"
    }

    private nonisolated func portsKickWorker(_ args: String) -> String? {
        let parsed = Self.parseOptionsStatic(args)
        guard let scope = Self.explicitSocketScope(options: parsed.options) else {
            return nil
        }

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let workspaceManager = AppDelegate.shared?.workspaceManagerFor(workspaceId: scope.workspaceId),
                      let workspace = workspaceManager.workspaces.first(where: { $0.id == scope.workspaceId }) else {
                    return
                }
                let validSurfaceIds = Set(workspace.panels.keys)
                workspace.pruneSurfaceMetadata(validSurfaceIds: validSurfaceIds)
                guard validSurfaceIds.contains(scope.panelId) else { return }
                PortScanner.shared.kick(workspaceId: scope.workspaceId, panelId: scope.panelId)
            }
        }
        return "OK"
    }

    private nonisolated func agentKickWorker(_ args: String) -> String? {
        let parsed = Self.parseOptionsStatic(args)
        guard let scope = Self.explicitSocketScope(options: parsed.options) else {
            return nil
        }

        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                // The shells send the panel id in `--tab` (C11-171): find the
                // workspace from the panel, or the kick never lands.
                guard let workspace = TerminalController.shellReportWorkspace(
                    panelId: scope.panelId, preferredWorkspaceId: scope.workspaceId) else { return }
                AgentDetector.shared.kick(workspaceId: workspace.id, panelId: scope.panelId)
            }
        }
        return "OK"
    }

    func processCommand(_ command: String) -> String {
        if let response = startupNotReadyResponse(for: command) { return response }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ERROR: Empty command" }

        // v2 protocol: newline-delimited JSON.
        if trimmed.hasPrefix("{") {
            return processV2Command(trimmed)
        }

        let parts = trimmed.split(separator: " ", maxSplits: 1).map(String.init)
        guard !parts.isEmpty else { return "ERROR: Empty command" }

        let cmd = parts[0].lowercased()
        let args = parts.count > 1 ? parts[1] : ""

        return withSocketCommandPolicy(commandKey: cmd, isV2: false) {
            switch cmd {
        case "ping":
            return "PONG"

        case "auth":
            return "OK: Authentication not required"

        case "list_windows":
            return listWindows()

        case "current_window":
            return currentWindow()

        case "focus_window":
            return focusWindow(args)

        case "new_window":
            return newWindow()

        case "close_window":
            return closeWindow(args)

        case "move_workspace_to_window":
            return moveWorkspaceToWindow(args)

        case "list_workspaces":
            return listWorkspaces()

	        case "new_workspace":
	            return newWorkspace()

	        case "new_split":
	            return newSplit(args)

        case "list_surfaces":
            return listSurfaces(args)

        case "focus_surface":
            return focusSurface(args)

        case "close_workspace":
            return closeWorkspace(args)

        case "select_workspace":
            return selectWorkspace(args)

        case "next_workspace", "next_window":
            workspaceManager?.selectNextWorkspace()
            return "OK"
        case "previous_workspace", "previous_window":
            workspaceManager?.selectPreviousWorkspace()
            return "OK"
        case "last_workspace", "last_window":
            workspaceManager?.navigateBack()
            return "OK"

        case "current_workspace":
            return currentWorkspace()

        case "send":
            return sendInput(args)

        case "send_key":
            return sendKey(args)

        case "send_surface":
            return sendInputToSurface(args)

        case "send_key_surface":
            return sendKeyToSurface(args)

        case "notify":
            return notifyCurrent(args)

        case "notify_surface":
            return notifySurface(args)

        case "notify_target":
            return notifyTarget(args)

        case "notify_turn_end":
            return notifyTarget(args, origin: .turnEnd)

        case "notify_needs_you":
            return notifyTarget(args, origin: .needsYou)

        case "list_notifications":
            return listNotifications()

        case "clear_notifications":
            return clearNotifications(args)

        case "set_app_focus":
            return setAppFocusOverride(args)

        case "simulate_app_active":
            return simulateAppDidBecomeActive()

        case "set_status":
            return setStatus(args)

        case "report_meta":
            return reportMeta(args)

        case "report_meta_block":
            return reportMetaBlock(args)

        case "clear_status":
            return clearStatus(args)

        case "set_agent_pid":
            return setAgentPID(args)

        case "clear_agent_pid":
            return clearAgentPID(args)

        case "clear_meta":
            return clearMeta(args)

        case "clear_meta_block":
            return clearMetaBlock(args)

        case "list_status":
            return listStatus(args)

        case "list_meta":
            return listMeta(args)

        case "list_meta_blocks":
            return listMetaBlocks(args)

        case "log":
            return appendLog(args)

        case "clear_log":
            return clearLog(args)

        case "list_log":
            return listLog(args)

        case "set_progress":
            return setProgress(args)

        case "clear_progress":
            return clearProgress(args)

        case "report_git_branch":
            return reportGitBranch(args)

        case "clear_git_branch":
            return clearGitBranch(args)

        case "report_pr":
            return reportPullRequest(args)

        case "report_review":
            return reportPullRequest(args)

        case "clear_pr":
            return clearPullRequest(args)

        case "report_ports":
            return reportPorts(args)

        case "clear_ports":
            return clearPorts(args)

        case "report_tty":
            return reportTTY(args)

        case "ports_kick":
            return portsKick(args)

        case "agent_kick":
            return agentKick(args)

        case "report_shell_state":
            return reportShellState(args)

        case "report_agent_activity":
            return reportAgentActivity(args)

        case "report_pwd":
            return reportPwd(args)

        case "sidebar_state":
            return sidebarState(args)

        case "reset_sidebar":
            return resetSidebar(args)

        case "read_screen":
            return readScreenText(args)


#if DEBUG
        case "send_workspace":
            return sendInputToWorkspace(args)

        case "set_shortcut":
            return setShortcut(args)

        case "simulate_shortcut":
            return simulateShortcut(args)

        case "simulate_type":
            return simulateType(args)

        case "simulate_file_drop":
            return simulateFileDrop(args)

        case "seed_drag_pasteboard_fileurl":
            return seedDragPasteboardFileURL()

        case "seed_drag_pasteboard_tabtransfer":
            return seedDragPasteboardPanelTransfer()

        case "seed_drag_pasteboard_sidebar_reorder":
            return seedDragPasteboardSidebarReorder()

        case "seed_drag_pasteboard_types":
            return seedDragPasteboardTypes(args)

        case "clear_drag_pasteboard":
            return clearDragPasteboard()

        case "drop_hit_test":
            return dropHitTest(args)

        case "drag_hit_chain":
            return dragHitChain(args)

        case "overlay_hit_gate":
            return overlayHitGate(args)

        case "overlay_drop_gate":
            return overlayDropGate(args)

        case "portal_hit_gate":
            return portalHitGate(args)

        case "sidebar_overlay_gate":
            return sidebarOverlayGate(args)

        case "terminal_drop_overlay_probe":
            return terminalDropOverlayProbe(args)

        case "activate_app":
            return activateApp()

        case "is_terminal_focused":
            return isTerminalFocused(args)

        case "read_terminal_text":
            return readTerminalText(args)

        case "render_stats":
            return renderStats(args)

        case "layout_debug":
            return layoutDebug()

        case "bonsplit_underflow_count":
            return bonsplitUnderflowCount()

        case "reset_bonsplit_underflow_count":
            return resetBonsplitUnderflowCount()

        case "empty_panel_count":
            return emptyPanelCount()

        case "reset_empty_panel_count":
            return resetEmptyPanelCount()

        case "focus_notification":
            return focusFromNotification(args)

        case "flash_count":
            return flashCount(args)

        case "reset_flash_counts":
            return resetFlashCounts()

        case "panel_snapshot":
            return panelSnapshot(args)

        case "panel_snapshot_reset":
            return panelSnapshotReset(args)

        case "screenshot":
            return captureScreenshot(args)
#endif

        case "help":
            return helpText()

        // Browser panel commands
        case "open_browser":
            return openBrowser(args)

        case "navigate":
            return navigateBrowser(args)

        case "browser_back":
            return browserBack(args)

        case "browser_forward":
            return browserForward(args)

        case "browser_reload":
            return browserReload(args)

        case "get_url":
            return getUrl(args)

        case "focus_webview":
            return focusWebView(args)

        case "is_webview_focused":
            return isWebViewFocused(args)

        case "list_panes":
            return listPanes()

        case "list_pane_surfaces":
            return listPaneSurfaces(args)

	        case "focus_pane":
	            return focusPane(args)

	        case "focus_surface_by_panel":
	            return focusSurfaceByPanel(args)

	        case "drag_surface_to_split":
	            return dragSurfaceToSplit(args)

	        case "new_pane":
	            return newPane(args)

        case "new_surface":
            return newSurface(args)

        // C11-14: read/write the default agent + per-agent configuration. Same
        // store the Settings UI binds to; live updates fan out via UserDefaults.
        case "default_agent":
            return defaultAgentCommand(args)

        case "agent_config":
            return agentConfigCommand(args)

        case "close_surface":
            return closeSurface(args)

        case "reload_config":
            return reloadConfig(args)

        case "refresh_surfaces":
            return refreshSurfaces(args)

            case "surface_health":
                return surfaceHealth(args)

            default:
                return "ERROR: Unknown command '\(cmd)'. Use 'help' for available commands."
            }
        }
    }

    func processV2Command(_ jsonLine: String) -> String {
        // v1 access-mode gating applies to v2 as well. We can't know which v2 method maps
        // to which v1 command without parsing, so parse first and then apply allow-list.

        guard let data = jsonLine.data(using: .utf8) else {
            return v2Encode(["ok": false, "error": ["code": "invalid_utf8", "message": "Invalid UTF-8"]])
        }

        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            return v2Encode(["ok": false, "error": ["code": "parse_error", "message": "Invalid JSON"]])
        }

        guard let dict = object as? [String: Any] else {
            return v2Encode(["ok": false, "error": ["code": "invalid_request", "message": "Expected JSON object"]])
        }

        let id: Any? = dict["id"]
        let rawMethod = (dict["method"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard !rawMethod.isEmpty else {
            return v2Error(id: id, code: "invalid_request", message: "Missing method")
        }
        // C11-248: resolve old method/param spellings once, here.
        let method = LegacyWireAliases.canonicalMethod(rawMethod)
        let params = LegacyWireAliases.canonicalParams(dict["params"] as? [String: Any] ?? [:])

        if CapabilityFeatures.current.supports(.canonicalRoutingKeys),
           let rejection = LegacyWireAliases.unsupportedRoutingKey(params) {
            return v2Error(id: id, code: rejection.code, message: rejection.message)
        }
        if let rejection = v2RejectUnresolvableTargetHandles(method: method, params: params) {
            return v2Error(id: id, code: rejection.code, message: rejection.message)
        }

        // C11-26: Methods on the socket-worker policy must be dispatched via
        // socketWorkerV2Response (off main); reaching processV2Command for one of
        // them means the routing layer mis-targeted the request, and falling
        // through to the main-actor handler would re-introduce the deadlock the
        // worker policy exists to avoid.
        guard Self.executionPolicy(forV2Method: method) == .mainActor else {
            // C11-26 review M2: in DEBUG, this routing bug should fail loudly so
            // CI catches it before it ships. Release-mode behavior (return an
            // invalid_dispatch error) is unchanged.
            #if DEBUG
            dlog("v2.invalid_dispatch method=\(method) — worker-policy method reached processV2Command")
            assertionFailure("\(method) is on the socket-worker policy and must not reach processV2Command")
            #endif
            return v2Error(
                id: id,
                code: "invalid_dispatch",
                message: "\(method) must run on the socket worker"
            )
        }

        if !isInitialSessionRestoreReady && !Self.isStartupIndependentV2Method(method) {
            return v2Error(id: id, code: "not_ready", message: Self.sessionNotReadyMessage)
        }


        return withSocketCommandPolicy(commandKey: method, isV2: true) {
            // surface.send_text / send_key / read_text / clear_history run on the
            // socket worker (off-main) via socketWorkerV2Response; the invalid_dispatch
            // guard above catches any mis-routed request before it reaches here.
            // All other methods route to their per-domain handler unit under
            // Sources/SocketHandlers/ via the v2DispatchExtracted seam (C11-159).
            if let extracted = v2DispatchExtracted(method, id: id, params: params) {
                return extracted
            }
            return v2Error(id: id, code: "method_not_found", message: "Unknown method")
        }
    }

    /// C11-159 dispatcher seam (v2). Routes a method whose per-domain handler
    /// unit lives under `Sources/SocketHandlers/` by its domain prefix. Returns
    /// nil only when no relocated domain owns the prefix, so the caller falls
    /// back to the identical `method_not_found` response. This is the handler
    /// seam DX-1 asks for; the router (parse/auth-gate/policy/main-sync) is
    /// unchanged. Runs on the main actor exactly like the switch it replaces.
    func v2DispatchExtracted(_ method: String, id: Any?, params: [String: Any]) -> String? {
        if method.hasPrefix("history.") { return v2DispatchHistory(method, id: id, params: params) }
        if method.hasPrefix("agent.") { return v2DispatchAgent(method, id: id, params: params) }
        if method.hasPrefix("config.") { return v2DispatchConfig(method, id: id, params: params) }
        if method.hasPrefix("window.") { return v2DispatchWindow(method, id: id, params: params) }
        // c11 (C11H-197): displays live beside windows.
        if method.hasPrefix("display.") { return v2DispatchWindow(method, id: id, params: params) }
        if method.hasPrefix("workspace.") { return v2DispatchWorkspace(method, id: id, params: params) }
        if method.hasPrefix("area.") { return v2DispatchPane(method, id: id, params: params) }
        // `panel.action` is the panel context-menu verb set (Misc); every other `panel.*` is the panel domain.
        if method == "panel.action" { return v2DispatchMisc(method, id: id, params: params) }
        if method.hasPrefix("panel.") { return v2DispatchSurface(method, id: id, params: params) }
        if method.hasPrefix("debug.") { return v2DispatchDebug(method, id: id, params: params) }
        if method.hasPrefix("browser.") {
            if let refusal = Self.showViewerBrowserRefusal(method: method, params: params) { return v2Result(id: id, refusal) }
            return v2DispatchBrowser(method, id: id, params: params)
        }
        if method.hasPrefix("theme.") { return v2DispatchTheme(method, id: id, params: params) }
        if method.hasPrefix("system.") || method.hasPrefix("auth.") || method.hasPrefix("app.") { return v2DispatchSystem(method, id: id, params: params) }
        if method.hasPrefix("snapshot.") { return v2DispatchSnapshot(method, id: id, params: params) }
        if method.hasPrefix("conversation.") { return v2DispatchConversation(method, id: id, params: params) }
        if method.hasPrefix("notification.") { return v2DispatchNotification(method, id: id, params: params) }
        if method == "feed.open" { return v2Result(id: id, v2FeedOpen(params: params)) }
        if method.hasPrefix("feed.") { return v2Error(id: id, code: "invalid_dispatch", message: "\(method) must run on the socket worker") }
        if method.hasPrefix("flag.") { return v2Error(id: id, code: "invalid_dispatch", message: "\(method) must run on the socket worker") }
        if method.hasPrefix("markdown.") || method.hasPrefix("feedback.") { return v2DispatchMarkdownFeedback(method, id: id, params: params) }
        if method.hasPrefix("settings.") || method.hasPrefix("sidebar.") || method.hasPrefix("session.") || method.hasPrefix("mailbox.") || method == "messages.view" { return v2DispatchMisc(method, id: id, params: params) }
        return nil
    }

}

// MARK: - agent.* domain (launch-agent)

extension TerminalController {
    /// v2 dispatch slice for the `agent.*` domain — the typed-agent launch
    /// primitive behind `c11 launch-agent` (docs/launch-agent-reference.md).
    func v2DispatchAgent(_ method: String, id: Any?, params: [String: Any]) -> String {
        switch method {
        case "agent.launch":
            return v2Result(id: id, self.v2AgentLaunch(params: params))
        case "agent.launch_status":
            return v2Result(id: id, self.v2AgentLaunchStatus(params: params))
        default:
            return v2Error(id: id, code: "method_not_found", message: "Unknown method")
        }
    }

    /// `agent.launch` — resolve a typed agent's launch plan, create the target
    /// surface (pane / workspace / fresh workspace), inject the identity env,
    /// stamp metadata, and type the composed command, atomically server-side.
    /// Parsing/planning runs off-main; only surface creation + stamping is
    /// main-synced (socket threading policy).
    nonisolated func v2AgentLaunch(params: [String: Any]) -> V2CallResult {
        let responseDeadline = Date().addingTimeInterval(8)
        guard !Thread.isMainThread else {
            return .err(
                code: "internal_error",
                message: "agent.launch must execute on the socket worker",
                data: nil
            )
        }
        guard let kindRaw = v2RawString(params, "type")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !kindRaw.isEmpty else {
            return .err(code: "invalid_params", message: "Missing required param: type", data: nil)
        }

        let launchFlagReason: String?
        if params["flag"] != nil {
            switch PanelAttentionReason.validate(params["flag"]) {
            case .success(let reason):
                launchFlagReason = reason
            case .failure(let error):
                return .err(code: "invalid_params", message: error.message, data: error.detailData)
            }
        } else {
            launchFlagReason = nil
        }
        let launchFlagActor: PanelAttentionActor
        if let rawActor = params["by"] as? String {
            guard rawActor == "operator" || rawActor == "agent",
                  let parsed = PanelAttentionActor(rawValue: rawActor) else {
                return .err(
                    code: "invalid_params",
                    message: "by must be one of: operator, agent",
                    data: nil
                )
            }
            launchFlagActor = parsed
        } else {
            launchFlagActor = .operator
        }
        let launchCallerSurfaceId: UUID?
        if let rawCaller = params["caller_surface_id"] as? String {
            let trimmedCaller = rawCaller.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCaller.isEmpty, let parsed = UUID(uuidString: trimmedCaller) else {
                return .err(
                    code: "invalid_params",
                    message: "caller_panel_id must be a UUID",
                    data: nil
                )
            }
            launchCallerSurfaceId = parsed
        } else if params["caller_surface_id"] != nil {
            return .err(
                code: "invalid_params",
                message: "caller_panel_id must be a UUID",
                data: nil
            )
        } else {
            launchCallerSurfaceId = nil
        }
        if launchFlagReason != nil,
           launchFlagActor == .agent,
           launchCallerSurfaceId == nil {
            return .err(
                code: "missing_caller_surface",
                message: "agent-raised flags require caller_panel_id",
                data: nil
            )
        }
        if params["delegated"] != nil, !(params["delegated"] is Bool) {
            return .err(code: "invalid_params", message: "delegated must be a boolean", data: nil)
        }
        if params["suppressed"] != nil, !(params["suppressed"] is Bool) {
            return .err(code: "invalid_params", message: "suppressed must be a boolean", data: nil)
        }
        if let delegated = params["delegated"] as? Bool,
           let suppressed = params["suppressed"] as? Bool,
           delegated != suppressed {
            return .err(code: "invalid_params", message: "delegated and suppressed aliases disagree", data: nil)
        }
        let launchDelegated = (params["delegated"] as? Bool) ?? (params["suppressed"] as? Bool) ?? false
        let newWorkspace = v2Bool(params, "new_workspace") ?? false
        // C11H-199: `split` puts the agent in a new area beside its target area
        // (right, down, left, up) instead of a new panel inside it, so a caller
        // can lay out agents without leaving an idle shell in each area.
        let splitDirection: SplitDirection?
        if let rawSplit = v2RawString(params, "split")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawSplit.isEmpty {
            let parsed: SplitDirection? = {
                switch rawSplit.lowercased() {
                case "right": return .right
                case "down": return .down
                case "left": return .left
                case "up": return .up
                default: return nil
                }
            }()
            guard let parsed else {
                return .err(code: "invalid_params", message: "split must be one of: right, down, left, up", data: nil)
            }
            guard !newWorkspace else {
                return .err(code: "invalid_params", message: "split is not supported with new_workspace", data: nil)
            }
            splitDirection = parsed
        } else {
            splitDirection = nil
        }

        // Ticket 12: --on <machine>. The agent's shell runs there; a --cwd is
        // a path on that machine and is not resolved against this Mac.
        let machineParam: V2MachineParam
        switch v2ResolveMachineParam(params, panelType: .terminal) {
        case .failure(let error): return error
        case .success(let value): machineParam = value
        }
        if machineParam.isRemote, newWorkspace {
            return .err(code: "invalid_params",
                message: "launch-agent: --on is not supported with --new-workspace; create the workspace, then launch with --on",
                data: nil)
        }

        let cwdOverride: String?
        switch machineParam.isRemote ? .inherit : CwdParamResolution.resolve(params["cwd"]) {
        case .inherit:
            cwdOverride = nil
        case .path(let path):
            cwdOverride = path
        case .invalid(let code, let message, let path):
            return .err(
                code: code,
                message: message,
                data: path.map { ["path": $0] }
            )
        }

        // Resolve inherited cwd from the surface that invoked the CLI, not the
        // app process. This snapshot is the only main-thread work before launch
        // planning; git/config I/O remains off-main.
        let contextGate = AgentLaunchDeadlineGate<AgentLaunchContextSnapshot>(deadline: responseDeadline) {
            MainActor.assumeIsolated {
                guard let workspaceManager = self.v2ResolveWorkspaceManager(params: params) else {
                    return .failure(.err(
                        code: "unavailable",
                        message: "TabManager not available",
                        data: nil
                    ))
                }
                let paneParam = self.v2UUID(params, "pane_id")
                if newWorkspace && (paneParam != nil || params["workspace_id"] != nil) {
                    return .failure(.err(
                        code: "invalid_params",
                        message: "new_workspace is mutually exclusive with area_id/workspace_id",
                        data: nil
                    ))
                }
                let callerWorkspace = launchCallerSurfaceId.flatMap {
                    AppDelegate.shared?.workspaceContainingPanel(
                        panelId: $0,
                        preferredWorkspaceId: nil
                    )?.workspace
                }
                let fallbackWorkspace: Workspace? = {
                    if newWorkspace {
                        // A background caller may live outside the selected
                        // workspace. Its workspace root is the inherited
                        // launch context; selected is only the no-caller
                        // compatibility fallback.
                        if let callerWorkspace { return callerWorkspace }
                        guard let selectedId = workspaceManager.selectedWorkspaceId else { return nil }
                        return workspaceManager.workspaces.first(where: { $0.id == selectedId })
                    }
                    return self.v2ResolveWorkspace(params: params, workspaceManager: workspaceManager)
                }()
                // The target workspace owns the stable root. The actual calling
                // surface owns the compatibility fallback when one is available.
                let workspaceRoot = fallbackWorkspace?.rootDirectory
                let launchingWorkspace = callerWorkspace ?? fallbackWorkspace
                let launchingSurfaceCwd = launchingWorkspace?.inheritedCwdForAgentLaunch(
                    callerPanelId: callerWorkspace == nil ? nil : launchCallerSurfaceId
                )
                return .success(
                    workspaceManager: workspaceManager,
                    paneId: paneParam,
                    workspaceRoot: workspaceRoot,
                    missionRoot: fallbackWorkspace?.missionRoot,
                    workspaceId: fallbackWorkspace?.id,
                    launchingSurfaceCwd: launchingSurfaceCwd
                )
            }
        }
        contextGate.enqueueOnMain()
        guard let contextSnapshot = contextGate.wait() else {
            return .err(code: "main_thread_timeout", message: "main thread did not respond within deadline", data: nil)
        }
        let workspaceManager: WorkspaceManager
        let paneParam: UUID?
        let workspaceRoot: String?
        let existingMissionRoot: String?
        let contextWorkspaceId: UUID?
        let launchingSurfaceCwd: String?
        switch contextSnapshot {
        case .success(let manager, let paneId, let root, let missionRoot, let workspaceId, let surfaceCwd):
            workspaceManager = manager
            paneParam = paneId
            workspaceRoot = root
            existingMissionRoot = missionRoot
            contextWorkspaceId = workspaceId
            launchingSurfaceCwd = surfaceCwd
        case .failure(let error):
            return error
        }

        // Same missing-root rule as every other new-surface rail: a deleted
        // root (a pruned worktree) falls through to the launching surface.
        // Stat off-main, and only when no explicit cwd outranks the root.
        let usableRoot = cwdOverride == nil ? Workspace.usableRootDirectory(workspaceRoot) : nil
        let cwdResolution = AgentLaunchWorkingDirectoryResolver.resolve(
            explicitCwd: cwdOverride,
            workspaceRoot: usableRoot,
            launchingSurfaceCwd: launchingSurfaceCwd
        )
        let gitContext = cwdResolution.path.flatMap {
            GitContextResolver.resolve(cwd: $0)
        }
        let cwdDecision = AgentLaunchWorkingDirectoryResolver.decision(
            for: cwdResolution,
            gitContext: gitContext
        )
        let cwdWarning: AgentLaunchWorkingDirectoryWarning?
        switch cwdDecision {
        case .allow(let warning):
            cwdWarning = warning
        }

        // Config + (for custom kinds) template I/O happens here, off-main.
        let userDefault = DefaultAgentConfigStore.shared.current
        let projectConfigMatch = DefaultAgentProjectConfig.find(for: cwdResolution)
        let projectConfig = projectConfigMatch?.config
        let userTemplate: UserAgentLaunchTemplate? =
            AgentType(rawValue: kindRaw) == nil ? UserAgentLaunchTemplate.load(kind: kindRaw) : nil

        // System prompt (append/replace/inherit + free-form text). The mode
        // gates the axis; text may be empty (blank slate on replace). An
        // unparseable mode string maps to nil (no override) rather than erroring
        // here — the planner is the single validation authority for the axis.
        var systemPromptSetting: SystemPromptSetting?
        if let modeRaw = v2RawString(params, "system_prompt_mode")?.trimmingCharacters(in: .whitespacesAndNewlines),
           let mode = SystemPromptSetting.Mode(rawValue: modeRaw.lowercased()) {
            systemPromptSetting = SystemPromptSetting(mode: mode, text: v2RawString(params, "system_prompt") ?? "")
        }

        let missionRoot = newWorkspace
            ? (cwdResolution.source != .launchingSurface ? cwdResolution.path : nil)
            : existingMissionRoot
        // Local launches only: a remote terminal never gets this Mac's mission path (C11H-51).
        let missionContext = WorkspaceMissionLaunchContext.forLaunch(isRemote: machineParam.isRemote, missionRoot: missionRoot)
        let request = AgentLaunchRequest(
            kind: kindRaw,
            model: v2RawString(params, "model"),
            effort: v2RawString(params, "effort"),
            task: v2RawString(params, "task"),
            prompt: v2RawString(params, "prompt"),
            systemPrompt: systemPromptSetting,
            extraEnv: missionContext.environment(v2StringMap(params, "env") ?? [:]),
            // C11-180: `config launch` rides its saved config's full-command
            // recipe field through here so this stays the one launch composer.
            commandOverride: v2RawString(params, "command_override"),
            promptHeadline: v2RawString(params, "prompt_headline")
        )
        let stagedPrompt: LaunchPromptStore.StagedPrompt?
        do {
            if let prompt = request.prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                stagedPrompt = try LaunchPromptStore.shared.stage(prompt: prompt)
            } else {
                stagedPrompt = nil
            }
        } catch {
            return .err(code: "prompt_staging_failed", message: "Could not stage the launch prompt", data: nil)
        }
        let plan: AgentLaunchPlan
        switch AgentLaunchPlanner.plan(
            request: request,
            userDefault: userDefault,
            projectConfig: projectConfig,
            userTemplate: userTemplate,
            promptFilePath: stagedPrompt?.url.path
        ) {
        case .failure(let error):
            if let stagedPrompt { LaunchPromptStore.shared.discard(stagedPrompt) }
            return .err(code: error.code, message: error.message, data: nil)
        case .success(let composed):
            plan = composed
        }

        var warnings = plan.warnings
        if let cwdWarning {
            warnings.append(cwdWarning.message)
        }
        if let binaryWarning = Self.agentLaunchBinaryWarning(launchLine: plan.launchLine) {
            warnings.append(binaryWarning)
        }

        let title = v2RawString(params, "title")?.trimmingCharacters(in: .whitespacesAndNewlines)
        // C11H-260: the commit runs on a main-queue hop that does not carry
        // this worker's socket context, so carry the fact of a socket request
        // to lineage. Without one, the caller is the sidebar's Chaos button:
        // c11's own launch. A request's source tag never makes it operator.
        let launchIsSocketRequest = SocketCommandContext.current != nil
        let launchOrigin: PanelOriginRequest? = !launchIsSocketRequest
            && v2RawString(params, "source") == AgentLaunchSource.chaos.rawValue
            ? .app(PanelOriginRequest.AppReason.chaos) : nil
        let commit: @MainActor () -> V2CallResult = {
            var result: V2CallResult = .err(code: "internal_error", message: "Failed to launch agent", data: nil)
            if launchFlagReason != nil,
               let launchCallerSurfaceId,
               AppDelegate.shared?.workspaceContainingPanel(
                   panelId: launchCallerSurfaceId,
                   preferredWorkspaceId: nil
               ) == nil {
                result = .err(
                    code: "caller_surface_not_found",
                    message: "Calling panel not found",
                    data: nil
                )
                return result
            }
            if launchDelegated,
               let launchCallerSurfaceId,
               AppDelegate.shared?.workspaceContainingPanel(
                   panelId: launchCallerSurfaceId,
                   preferredWorkspaceId: nil
               ) == nil {
                result = .err(
                    code: "caller_surface_not_found",
                    message: "Calling panel not found",
                    data: nil
                )
                return result
            }
            let callerWantsFocus = self.v2Bool(params, "focus") ?? true
            let focus = self.v2FocusAllowed(requested: callerWantsFocus)

            var launchKey: String?
            let ws: Workspace
            let panel: TerminalPanel
            let paneUUID: UUID?
            if newWorkspace {
                // Identity env rides workspace creation so it is present at
                // PTY birth; the launch line is *typed* into the interactive
                // shell below (queue-until-ready, same as the A button) rather
                // than baked as the ghostty spawn command — a spawn command
                // execs over the shell (agent exit kills the surface) and
                // skips shell rc, which changes PATH-wrapper resolution.
                // autoWelcome is suppressed: this workspace hosts an agent,
                // not the onboarding grid.
                let created = PanelLineage.shared.withCreator(launchCallerSurfaceId, socketRequest: launchIsSocketRequest,
                                                              fallback: launchOrigin) {
                    workspaceManager.addWorkspace(
                        workingDirectory: cwdResolution.path,
                        establishRootFromWorkingDirectory: cwdResolution.source != .launchingSurface,
                        initialTerminalEnvironment: plan.env,
                        select: focus,
                        eagerLoadTerminal: !focus,
                        autoWelcomeIfNeeded: false
                    )
                }
                guard let initialPanel = created.focusedTerminalPanel else {
                    result = .err(code: "internal_error", message: "New workspace has no terminal panel", data: nil)
                    return result
                }
                ws = created
                panel = initialPanel
                paneUUID = created.bonsplitController.focusedPaneId?.id
            } else {
                guard let target = self.v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                    result = .err(code: "not_found", message: "Workspace not found", data: nil)
                    return result
                }
                guard target.id == contextWorkspaceId, target.missionRoot == missionRoot else {
                    result = .err(code: "launch_context_changed", message: String(localized: "agentLaunch.missionRootChanged", defaultValue: "Workspace root changed while preparing the launch; retry."), data: nil)
                    return result
                }
                if focus {
                    self.v2MaybeFocusWindow(for: workspaceManager)
                    self.v2MaybeSelectWorkspace(workspaceManager, workspace: target)
                }
                let paneId: PaneID? = {
                    if let paneParam {
                        return target.bonsplitController.allPaneIds.first(where: { $0.id == paneParam })
                    }
                    return target.bonsplitController.focusedPaneId
                }()
                guard let paneId else {
                    result = .err(code: "not_found", message: "Area not found", data: nil)
                    return result
                }
                // C11H-116: a retry of a launch that is still pending is the same launch, not a second agent.
                let machineName: String = { if case .on(let machine) = machineParam.request { return machine }; return "local" }()
                launchKey = LaunchIdentity.key(workspaceID: target.id, machine: machineName, request: request,
                    cwd: machineParam.isRemote ? machineParam.remoteCwd : cwdResolution.path)
                if let launchKey, let pending = target.pendingLaunchPanel(forKey: launchKey) {
                    if let stagedPrompt { LaunchPromptStore.shared.discard(stagedPrompt) }
                    var agent: [String: Any] = ["type": plan.kind]
                    agent["model"] = plan.model.isEmpty ? NSNull() : plan.model
                    agent["task"] = self.v2OrNull(request.task)
                    result = .ok([
                        "agent": agent,
                        "deduplicated": true,
                        "startup": "pending",
                        "workspace_id": target.id.uuidString,
                        "workspace_ref": self.v2Ref(kind: .workspace, uuid: target.id),
                        "surface_id": pending.id.uuidString,
                        "surface_ref": self.v2Ref(kind: .surface, uuid: pending.id),
                        "warnings": ["A launch with the same agent, task and prompt is still pending in this workspace; no second agent was started."]
                    ])
                    return result
                }
                guard let created = PanelLineage.shared.withCreator(launchCallerSurfaceId, socketRequest: launchIsSocketRequest,
                                                                    fallback: launchOrigin, operation: { () -> TerminalPanel? in
                    let launchCwd = machineParam.isRemote ? machineParam.remoteCwd : cwdResolution.path
                    // Agents go to another machine only when asked (--on);
                    // the resolved local cwd must never become a remote one.
                    let launchMachine: HCMachineRequest = machineParam.isRemote ? machineParam.request : .local
                    if let splitDirection {
                        guard let sourcePanelId = target.bonsplitController.selectedTab(inPane: paneId)
                            .flatMap({ target.tabIdFromBonsplitTabId($0.id) }) else { return nil }
                        return target.newTerminalSplit(
                            from: sourcePanelId,
                            orientation: splitDirection.orientation,
                            insertFirst: splitDirection.insertFirst,
                            focus: focus,
                            workingDirectory: launchCwd,
                            startupEnvironment: plan.env,
                            machine: launchMachine
                        )
                    }
                    return target.newTerminalSurface(
                        inPane: paneId,
                        focus: focus,
                        workingDirectory: launchCwd,
                        startupEnvironment: plan.env,
                        machine: launchMachine
                    )
                }) else {
                    result = .err(code: "internal_error", message: "Failed to create panel", data: nil)
                    return result
                }
                ws = target
                panel = created
                paneUUID = splitDirection == nil ? paneId.id : (target.paneIdForPanel(created.id)?.id ?? paneId.id)
                // A surface created in an unselected workspace stays lazily
                // unattached (`tty: null`) and would never flush a queued
                // command — kick the background start like
                // `launchInExistingSurface` does (C11-121), then use the same
                // queue-until-ready delivery as the A button.
                if panel.surface.surface == nil {
                    panel.surface.requestBackgroundSurfaceStartIfNeeded()
                }
            }

            panel.launchKey = launchKey
            do {
                try AgentLaunchAttentionSequencer.stampThenSend(
                    stampIdentity: {
                        ws.stampAgentLaunchIdentity(
                            surfaceId: panel.id,
                            kind: plan.kind,
                            model: plan.model,
                            task: request.task,
                            title: title
                        )
                    },
                    stampDelegation: {
                        if launchDelegated {
                            _ = try PanelAttentionService.shared.delegate(
                                workspaceId: ws.id,
                                surfaceId: panel.id,
                                ownerPanelId: launchCallerSurfaceId,
                                by: .operator
                            )
                        }
                    },
                    stampFlag: {
                        if let launchFlagReason {
                            _ = try PanelAttentionService.shared.raise(
                                workspaceId: ws.id,
                                surfaceId: panel.id,
                                reason: launchFlagReason,
                                callerPanelId: launchCallerSurfaceId,
                                by: launchFlagActor,
                                title: ws.panelTitle(panelId: panel.id) ?? panel.displayTitle
                            )
                        }
                        if let stagedPrompt {
                            try LaunchPromptStore.shared.retain(stagedPrompt, owner: panel.launchPromptOwner)
                        }
                    },
                    sendCommand: {
                        // Attention is committed before the launch line can
                        // run, so even a fast completion cannot escape
                        // dispatch-time suppression.
                        let isLive: @MainActor () -> Bool = { [weak workspaceManager, weak panel] in
                            guard let workspaceManager, let panel,
                                  let live = workspaceManager.workspaces.first(where: { $0.id == ws.id }) else { return false }
                            return live.terminalPanel(for: panel.id) === panel
                        }
                        if machineParam.isRemote, let stagedPrompt {
                            // Ticket 12: the prompt file must exist on that
                            // machine; compose with the path it lands at.
                            panel.submitRemoteLaunch(promptURL: stagedPrompt.url, isLive: isLive) { remotePath in
                                guard case .success(let remote) = AgentLaunchPlanner.plan(
                                    request: request, userDefault: userDefault, projectConfig: projectConfig,
                                    userTemplate: userTemplate, promptFilePath: remotePath
                                ) else { return nil }
                                return LaunchPromptDelivery.Plan(launchLine: remote.launchLine, delayedPrompt: remote.delayedPrompt)
                            }
                        } else {
                            // A remote launch has no mission context, so its line goes out unchanged.
                            panel.submitLaunchPlan(LaunchPromptDelivery.Plan(
                                launchLine: missionContext.command(plan.launchLine), delayedPrompt: plan.delayedPrompt
                            ), isLive: isLive)
                        }
                    }
                )
            } catch let error as PanelMetadataStore.WriteError {
                result = .err(code: "invalid_params", message: error.message, data: error.detailData)
                return result
            } catch {
                result = .err(code: "internal_error", message: "\(error)", data: nil)
                return result
            }

            // Pathfinder: watch the first minute for a start that failed on
            // screen; `agent.launch_status` (launch-agent --wait-ready) reads it.
            ws.watchAgentLaunch(panel: panel, kind: plan.kind, launchLine: plan.launchLine,
                                hasPrompt: stagedPrompt != nil, localFolder: cwdResolution.path)

            // Make the just-minted refs resolvable by the caller's next command.
            self.v2RefreshKnownRefs()

            let windowId = self.v2ResolveWindowId(workspaceManager: workspaceManager)
            var agent: [String: Any] = ["type": plan.kind]
            agent["model"] = plan.model.isEmpty ? NSNull() : plan.model
            agent["effort"] = plan.effort.isEmpty ? NSNull() : plan.effort
            agent["task"] = self.v2OrNull(request.task)
            agent["flag"] = self.v2OrNull(launchFlagReason)
            agent["delegated"] = launchDelegated
            agent["suppressed"] = launchDelegated
            var launchResult: [String: Any] = [
                "agent": agent,
                "command": plan.launchLine,
                "prompt_file": self.v2OrNull(stagedPrompt?.url.path),
                "startup": "pending",
                "startup_process": NSNull(),
                "window_id": self.v2OrNull(windowId?.uuidString),
                "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": self.v2OrNull(paneUUID?.uuidString),
                "pane_ref": paneUUID.map { self.v2Ref(kind: .pane, uuid: $0) } ?? NSNull(),
                "surface_id": panel.id.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: panel.id),
                // C11H-218: an --on launch reports the folder on that machine (nil: its home-relative default),
                // never this Mac's workspace root, which it did not use.
                "cwd": machineParam.isRemote ? self.v2OrNull(machineParam.remoteCwd) : self.v2OrNull(cwdResolution.path),
                "cwd_source": machineParam.isRemote
                    ? self.v2OrNull(machineParam.remoteCwd == nil ? nil : AgentLaunchWorkingDirectorySource.explicit.rawValue)
                    : self.v2OrNull(cwdResolution.source?.rawValue),
                "config_source": self.v2OrNull(projectConfigMatch?.sourcePath),
                "warnings": warnings,
                "warning_details": cwdWarning.map { [$0.payload] } ?? []
            ]
            let ignored = projectConfigMatch?.ignoredProjectFields(for: plan.agentType) ?? []
            if !ignored.isEmpty {
                launchResult["ignored_project_fields"] = ignored
            }
            result = .ok(launchResult)

            // C11-178 rail-1: record the resolved launch. `plan` exposes model/
            // effort as scalars ("" = inherit → normalized to nil). Dispatched
            // off-main. C11-180: `config launch` passes `source=socket` +
            // `config_id` + the resolved system-prompt mode so config-originated
            // launches are honestly tagged and carry their config id.
            let launchSource = AgentLaunchSource(rawValue: self.v2RawString(params, "source") ?? "")
                ?? .launchAgent
            let launchConfigId = self.v2RawString(params, "config_id")
            let systemPromptMode = request.systemPrompt?.mode.rawValue
            if let store = AgentLaunchStatsStore.shared {
                let stats = ResolvedLaunch(
                    harness: plan.kind,
                    model: plan.model,
                    effort: plan.effort,
                    systemPromptMode: systemPromptMode,
                    configId: launchConfigId
                )
                DispatchQueue.global(qos: .utility).async { store.recordLaunch(stats, source: launchSource) }
            }
            // C11-180 (R2): a `config launch` keeps `recent` in
            // `agent-configs.json` current — durable telemetry and the record
            // `c11 config recent` / `--pin-current` read. Off the critical path;
            // never fails the launch.
            if let launchConfigId {
                let recent = RecentAgentConfig(
                    configId: launchConfigId,
                    harness: plan.kind,
                    model: plan.model.isEmpty ? nil : plan.model,
                    effort: plan.effort.isEmpty ? nil : plan.effort,
                    observedAt: Date(),
                    source: "launch",
                    fieldSources: ["model": "launch", "effort": "launch"]
                )
                DispatchQueue.global(qos: .utility).async {
                    try? AgentConfigLibraryStore.shared.recordRecent(recent)
                }
            }
            return result
        }
        let commitGate = AgentLaunchDeadlineGate<V2CallResult>(deadline: responseDeadline) {
            MainActor.assumeIsolated {
                let outcome = commit()
                if case .err = outcome, let stagedPrompt {
                    DispatchQueue.global(qos: .utility).async { LaunchPromptStore.shared.discard(stagedPrompt) }
                }
                return outcome
            }
        }
        commitGate.enqueueOnMain()
        guard let outcome = commitGate.wait() else {
            if commitGate.cancelledBeforeStart, let stagedPrompt {
                LaunchPromptStore.shared.discard(stagedPrompt)
            }
            return .err(code: "main_thread_timeout", message: "main thread did not respond within the launch deadline", data: nil)
        }
        guard case .ok(let rawPayload) = outcome, var payload = rawPayload as? [String: Any],
              let wsRaw = payload["workspace_id"] as? String, let wsId = UUID(uuidString: wsRaw),
              let panelRaw = payload["surface_id"] as? String, let panelId = UUID(uuidString: panelRaw) else { return outcome }
        let probeDeadline = min(responseDeadline, Date().addingTimeInterval(5))
        let observed = AgentStartupProbe.observe(ttyName: {
            let snapshot = AgentLaunchDeadlineGate<String?>(deadline: probeDeadline) {
                MainActor.assumeIsolated {
                    guard let ws = workspaceManager.workspaces.first(where: { $0.id == wsId }),
                          ws.terminalPanel(for: panelId) != nil else { return nil }
                    return ws.panelTTYNames[panelId]
                }
            }
            snapshot.enqueueOnMain()
            return snapshot.wait() ?? nil
        }, expectedKind: plan.kind, deadline: probeDeadline)
        // A running Claude can sit on its folder-trust chooser with `No, exit`
        // highlighted: a blind Return would end the seat. Look at the screen once
        // the process is seen and say so instead of `started`.
        let startup = AgentStartupProbe.settleOnScreen(
            observed,
            expectedKind: plan.kind,
            deadline: probeDeadline,
            readScreen: {
                let gate = AgentLaunchDeadlineGate<AgentStartupProbe.ScreenRead?>(
                    deadline: min(probeDeadline, Date().addingTimeInterval(1))
                ) {
                    MainActor.assumeIsolated {
                        guard let ws = workspaceManager.workspaces.first(where: { $0.id == wsId }),
                              let terminal = ws.terminalPanel(for: panelId),
                              let surface = terminal.surface.surface,
                              let region = self.capturePromptInputRegion(surface: surface, harness: plan.kind) else { return nil }
                        let classification = PromptInputClassifier.classify(region, harness: plan.kind)
                        let state = classification.state
                        return AgentStartupProbe.ScreenRead(
                            state: state,
                            dialog: state == .dialog
                                ? (classification.dialogKind.flatMap(PromptChooserKind.init(rawValue:))
                                    ?? PromptInputClassifier.chooserKind(region, harness: plan.kind))
                                : nil
                        )
                    }
                }
                gate.enqueueOnMain()
                return gate.wait() ?? nil
            }
        )
        payload["startup"] = startup.status.rawValue
        if let dialog = startup.dialog {
            payload["startup_dialog"] = dialog
        }
        if let process = startup.process {
            payload["startup_process"] = ["pid": process.pid, "executable": process.executable]
        }
        return .ok(payload)
    }

    /// `agent.launch_status` — Pathfinder: the launch watch's verdict for a
    /// panel `agent.launch` created (`pending`, `ready`, `failed`,
    /// `needs_operator`, `quiet`). Lock-guarded read; never touches main.
    nonisolated func v2AgentLaunchStatus(params: [String: Any]) -> V2CallResult {
        guard let raw = (params["surface_id"] as? String) ?? (params["panel_id"] as? String),
              let panelId = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return .err(code: "invalid_params", message: "agent.launch_status requires panel_id (a UUID)", data: nil)
        }
        guard let report = AgentLaunchWatcher.report(panelId: panelId) else {
            return .err(code: "not_found", message: "No launch watch for that panel (not launched by launch-agent, or over ten minutes ago)", data: nil)
        }
        var payload = report.payload
        payload["panel_id"] = panelId.uuidString
        return .ok(payload)
    }

    /// Best-effort binary availability check for the launch line's argv[0].
    /// A warning, never a hard error: the app process PATH (especially when
    /// c11 was launched from Finder) is poorer than the login-shell PATH a
    /// surface actually gets, so an absent binary here may still resolve in
    /// the pane. Searches the bundled wrapper dir, the app PATH, and the
    /// common user-install dirs.
    nonisolated static func agentLaunchBinaryWarning(launchLine: String) -> String? {
        // A kind may put assignments before its command, with quoted values (`C11_AGENT_PROMPT='Read …' dsh web`).
        let assignments = #"^\s*(?:[A-Za-z_][A-Za-z0-9_]*=(?:'[^']*'|"(?:[^"\\]|\\.)*"|\\.|[^\s'"\\])*(?:\s+|$))*"#
        let command = launchLine.replacingOccurrences(of: assignments, with: "", options: .regularExpression)
        guard let binary = command.split(separator: " ").first.map(String.init),
              !binary.isEmpty else { return nil }
        guard !isShellBuiltin(binary) else { return nil }
        let fm = FileManager.default
        if binary.contains("/") {
            return fm.isExecutableFile(atPath: (binary as NSString).expandingTildeInPath)
                ? nil
                : "launch binary not found: \(binary)"
        }
        var dirs: [String] = []
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin").path {
            dirs.append(bundled)
        }
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            dirs.append(contentsOf: path.split(separator: ":").map(String.init))
        }
        let home = fm.homeDirectoryForCurrentUser.path
        dirs.append(contentsOf: [
            "/opt/homebrew/bin", "/usr/local/bin",
            "\(home)/.local/bin", "\(home)/bin", "\(home)/.grok/bin"
        ])
        for dir in dirs where fm.isExecutableFile(atPath: "\(dir)/\(binary)") {
            return nil
        }
        return "binary '\(binary)' not found on the app PATH or common install dirs; the panel's login shell may still resolve it"
    }

    nonisolated private static func isShellBuiltin(_ name: String) -> Bool {
        switch name {
        case ":", "!", ".", "[", "[[", "]]", "{", "}", "time",
             "alias", "autoload", "bg", "bindkey", "break", "builtin", "bye", "cap", "cd", "chdir",
             "command", "comparguments", "compcall", "compctl", "compdescribe", "compfiles", "compgroups",
             "compquote", "comptags", "comptry", "compvalues", "continue", "declare", "dirs", "disable",
             "disown", "do", "done", "echo", "echotc", "echoti", "elif", "else", "emulate", "enable",
             "esac", "eval", "exec", "exit", "export", "false", "fc", "fg", "fi", "float", "for",
             "foreach", "function", "functions", "getcap", "getln", "getopts", "hash", "history", "if",
             "integer", "jobs", "kill", "let", "limit", "local", "log", "logout", "noglob", "popd",
             "print", "printf", "pushd", "pwd", "read", "readonly", "rehash", "repeat", "return", "sched",
             "select", "set", "setopt", "shift", "source", "stat", "suspend", "test", "then",
             "times", "trap", "true", "ttyctl", "type", "typeset", "ulimit", "umask", "unalias", "unfunction",
             "unhash", "unlimit", "unset", "unsetopt", "until", "vared", "wait", "while", "whence", "where",
             "which", "zcompile", "zformat", "zle", "zmodload", "zparseopts", "zprof", "zpty", "zregexparse",
             "zsocket", "zstyle", "ztcp":
            return true
        default:
            return false
        }
    }
}
