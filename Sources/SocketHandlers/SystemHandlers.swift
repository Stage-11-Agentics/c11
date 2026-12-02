import AppKit
import Carbon.HIToolbox
import CryptoKit
import Foundation
import Bonsplit
import WebKit

// C11-159: per-domain socket handler unit extracted verbatim from
// TerminalController.swift. Mechanical relocation, zero behavior change.
extension TerminalController {
    /// v2 dispatch slice for the `system.*,auth.*,app.*` domain(s).
    /// Byte-identical routing and wire responses to the original processV2Command cases.
    func v2DispatchSystem(_ method: String, id: Any?, params: [String: Any]) -> String {
        switch method {
        case "system.ping":
            // is_terminating_app: C11-24 — exposed so the claude-hook
            // CLI can query "is the app shutting down?" in 250 ms before
            // deciding whether to skip-clear during SessionEnd. Read off
            // the AppDelegate (single shared instance, BoolGet semantics
            // — no synchronisation needed since the field flips once
            // and never back).
            return v2Ok(id: id, result: [
                "pong": true,
                "is_terminating_app": (AppDelegate.shared?.isTerminatingApp ?? false)
            ])
        case "system.capabilities":
            return v2Ok(id: id, result: v2Capabilities())
        case "system.identify":
            return v2Ok(id: id, result: v2Identify(params: params))
        case "system.brand":
            return v2Ok(id: id, result: v2SystemBrand())
        case "system.tree":
            return v2Result(id: id, self.v2SystemTree(params: params))
        case "auth.login":
            return v2Ok(
                id: id,
                result: [
                    "authenticated": true,
                    "required": accessMode.requiresPasswordAuth
                ]
            )
        case "app.restart":
            return v2Result(id: id, self.v2AppRestart(params: params))
        case "app.focus_override.set":
            return v2Result(id: id, self.v2AppFocusOverride(params: params))
        case "app.simulate_active":
            return v2Result(id: id, self.v2AppSimulateActive())
        default:
            return v2Error(id: id, code: "method_not_found", message: "Unknown method")
        }
    }

    nonisolated func v2Capabilities() -> [String: Any] {
        var methods: [String] = [
            "agent.event.append",
            "agent.prompt_cache.report",
            "agent.report",
            "mailbox.native.subscribe",
            "agents.list",
            "journal.clear",
            "journal.status",
            "system.ping",
            "system.capabilities",
            "system.fleet",
            "system.identify",
            "system.brand",
            "system.tree",
            "hc.diagnostics",
            "hc.call",
            "restore.status",
            "restore.run",
            "history.list",
            "history.back",
            "history.forward",
            "auth.login",
            "window.list",
            "window.current",
            "window.focus",
            "window.create",
            "window.close",
            "workspace.list",
            "workspace.create",
            "workspace.select",
            "workspace.current",
            "workspace.close",
            "workspace.move_to_window",
            "workspace.reorder",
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
            "workspace.group.set_metadata",
            "workspace.group.get_metadata",
            "workspace.group.clear_metadata",

            "workspace.rename",
            "workspace.set_root",
            "workspace.get_root",
            "workspace.action",
            "workspace.next",
            "workspace.previous",
            "workspace.last",
            "workspace.remote.configure",
            "workspace.remote.reconnect",
            "workspace.remote.disconnect",
            "workspace.remote.status",
            "workspace.remote.terminal_session_end",
            "workspace.set_metadata",
            "workspace.get_metadata",
            "workspace.clear_metadata",
            "workspace.apply",
            "workspace.recents.list",
            "workspace.recents.pin",
            "workspace.recents.unpin",
            "workspace.recents.remove",
            "workspace.recents.resolve",
            "workspace.create_in_directory",
            "settings.open",
            "settings.shortcuts.list",
            "settings.shortcuts.set",
            "settings.shortcuts.reset",
            "feedback.open",
            "feedback.submit",
            "panel.list",
            "panel.current",
            "panel.family",
            "panel.focus",
            "panel.split",
            "panel.create",
            "panel.close",
            "panel.drag_to_split",
            "panel.move",
            "panel.reorder",
            "panel.action",
            "panel.refresh",
            "panel.health",
            "debug.terminals",
            "debug.portal.snapshot",
            "panel.send_text",
            "panel.send_key",
            "panel.retry_input",
            "panel.read_text",
            "panel.clear_history",
            "panel.end_status",
            "panel.trigger_flash",
            "panel.cancel_flash",
            "panel.set_metadata",
            "panel.get_metadata",
            "panel.locate",
            "panel.clear_metadata",
            "panel.set_custom_color",
            "panel.get_titlebar_state",
            "panel.set_titlebar_visibility",
            "panel.set_titlebar_collapsed",
            // C11-337: the v0.67 CLI decides its vocabulary tier by probing for
            // `tab.list`; advertising it keeps that CLI on tab spellings, which
            // `LegacyWireAliases` still accepts. The one non-canonical entry.
            "tab.list",
            "agent.launch",
            "agent.launch_status",
            "flag.raise",
            "flag.lower",
            "flag.list",
            "flag.delegate",
            "flag.undelegate",
            "flag.kind.list",
            "flag.kind.set",
            "flag.kind.rm",
            "machine.list",
            "machine.set",
            "machine.rm",
            "machine.unlink",
            "machine.link_session",
            "config.list",
            "config.recent",
            "config.stats",
            "config.save",
            "config.edit",
            "config.rm",
            "config.reorder",
            "config.default",
            "config.launch",
            "chaos.draw",
            "chaos.cast",
            "mailbox.resolve",
            "area.list",
            "area.focus",
            "area.panels",
            "area.create",
            "area.resize",
            "area.swap",
            "area.break",
            "area.join",
            "area.last",
            "area.confirm",
            "area.set_metadata",
            "area.get_metadata",
            "area.clear_metadata",
            "notification.create",
            "notification.create_for_panel",
            "notification.create_for_target",
            "notification.list",
            "notification.level.get",
            "notification.level.set",
            "notification.sound.get",
            "notification.sound.set",
            "notification.clear",
            "app.focus_override.set",
            "app.simulate_active",
            "markdown.open",
            "markdown.get_content",
            "show.open",
            "show.close",
            "sidebar.state",
            "browser.open_split",
            "browser.profiles.list",
            "browser.profiles.add",
            "browser.profiles.rename",
            "browser.profiles.clear",
            "browser.profiles.delete",
            "browser.navigate",
            "browser.back",
            "browser.forward",
            "browser.reload",
            "browser.url.get",
            "browser.snapshot",
            "browser.eval",
            "browser.wait",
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
            "browser.get.title",
            "browser.get.count",
            "browser.get.box",
            "browser.get.styles",
            "browser.is.visible",
            "browser.is.enabled",
            "browser.is.checked",
            "browser.focus_webview",
            "browser.is_webview_focused",
            "browser.keep_live",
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
            "browser.frame.main",
            "browser.dialog.accept",
            "browser.dialog.dismiss",
            "browser.download.wait",
            "browser.cookies.get",
            "browser.cookies.set",
            "browser.cookies.clear",
            "browser.storage.get",
            "browser.storage.set",
            "browser.storage.clear",
            "browser.panel.new",
            "browser.panel.list",
            "browser.panel.switch",
            "browser.panel.close",
            "browser.console.list",
            "browser.console.clear",
            "browser.errors.list",
            "browser.highlight",
            "browser.state.save",
            "browser.state.load",
            "browser.addinitscript",
            "browser.addscript",
            "browser.addstyle",
            "browser.viewport.set",
            "browser.geolocation.set",
            "browser.offline.set",
            "browser.trace.start",
            "browser.trace.stop",
            "browser.network.route",
            "browser.network.unroute",
            "browser.network.requests",
            "browser.screencast.start",
            "browser.screencast.stop",
            "browser.input_mouse",
            "browser.input_keyboard",
            "browser.input_touch",
        ]
        if CapabilityFeatures.current.supports(.windowResize) {
            methods.append("window.resize")
        }
        // c11 (C11H-197)
        if CapabilityFeatures.current.supports(.windowName) { methods.append("window.set_name") }
        if CapabilityFeatures.current.supports(.windowTheme) { methods.append("window.set_theme") }
        if CapabilityFeatures.current.supports(.windowMove) { methods.append("window.move") }
        if CapabilityFeatures.current.supports(.displayList) { methods.append("display.list") }
#if DEBUG
        methods.append(contentsOf: [
            "debug.shortcut.set",
            "debug.shortcut.simulate",
            "debug.type",
            "debug.terminal.operator_keys",
            "debug.terminal.scroll_viewport",
            "debug.terminal.runtime_start_hold",
            "debug.feed_answer.hold_after_paste",
            "debug.mailbox.refuse_return_check",
            "debug.app.activate",
            "debug.command_palette.toggle",
            "debug.command_palette.rename_panel.open",
            "debug.command_palette.visible",
            "debug.command_palette.selection",
            "debug.command_palette.results",
            "debug.command_palette.rename_input.interact",
            "debug.command_palette.rename_input.delete_backward",
            "debug.command_palette.rename_input.selection",
            "debug.command_palette.rename_input.select_all",
            "debug.browser.address_bar_focused",
            "debug.browser.favicon",
            "debug.browser.simulate_web_content_termination",
            "debug.sidebar.visible",
            "debug.terminal.is_focused",
            "debug.terminal.read_text",
            "debug.terminal.render_stats",
            "debug.layout",
            "debug.portal.stats",
            "debug.bonsplit_underflow.count",
            "debug.bonsplit_underflow.reset",
            "debug.empty_area.count",
            "debug.empty_area.reset",
            "debug.notification.focus",
            "debug.notification.open",
            "debug.flash.count",
            "debug.flash.reset",
            "debug.panel_snapshot",
            "debug.panel_snapshot.reset",
            "debug.window.screenshot",
            "debug.panel_sheet.open",
            "debug.panel_rail.open",
            "debug.panel_strip.scroll",
            "debug.panel_sheet.hover",
            "debug.panel_sheet.motion_scale",
            "debug.panel_sheet.detail",
            "debug.session.round_trip",
            "debug.session.round_trip_workspaces",
        ])
#endif

        if CapabilityFeatures.current.supports(.terminalSelection) {
            methods.append("panel.read_selection")
        }
        if CapabilityFeatures.current.supports(.terminalInputState) {
            methods.append("panel.input_state")
        }
        if CapabilityFeatures.current.supports(.feedAsks) {
            methods.append("feed.list")
            methods.append("feed.answer")
            methods.append("feed.open")
            methods.append("feed.note_display")
        }
        if CapabilityFeatures.current.supports(.markdownAgentCLI) {
            methods.append(contentsOf: [
                "markdown.scroll", "markdown.navigate", "markdown.history", "markdown.links", "markdown.backlinks",
                "markdown.visible", "markdown.theme", "markdown.typeface", "markdown.font",
                "markdown.open_external"
            ])
        }

        let runtime = systemCapabilitiesRuntimeSnapshot()
        return [
            "protocol": "cmux-socket",
            "version": 2,
            "socket_path": runtime.socketPath,
            "access_mode": runtime.accessMode,
            "methods": methods.sorted(),
            "features_version": CapabilityFeatures.schemaVersion,
            "features": CapabilityFeatures.current.payload,
            "server": C11BuildIdentity(info: Bundle.main.infoDictionary ?? [:]).payload
        ]
    }

    private func v2Identify(params: [String: Any]) -> [String: Any] {
        let workspaceManager = v2ResolveWorkspaceManager(params: params)
        // C11-537: the caller block below resolves through
        // workspaceContainingPanel and does not need the active manager.
        // Keep the historical both-null response only when that panel
        // cannot be located either. Focused stays empty without a manager.
        if workspaceManager == nil, !v2IdentifyCallerPanelLocated(params: params) {
            return [
                "socket_path": socketPath,
                "focused": NSNull(),
                "caller": NSNull()
            ]
        }

        var focused: [String: Any] = [:]
        if let workspaceManager {
            v2MainSync {
                let windowId = v2ResolveWindowId(workspaceManager: workspaceManager)
                if let wsId = workspaceManager.selectedWorkspaceId,
                   let ws = workspaceManager.workspaces.first(where: { $0.id == wsId }) {
                    let paneUUID = ws.bonsplitController.focusedPaneId?.id
                    let surfaceUUID = ws.focusedPanelId
                    focused = [
                        "window_id": v2OrNull(windowId?.uuidString),
                        "window_ref": v2Ref(kind: .window, uuid: windowId),
                        "workspace_id": wsId.uuidString,
                        "workspace_ref": v2Ref(kind: .workspace, uuid: wsId),
                        "root_directory": v2OrNull(ws.rootDirectory),
                        "pane_id": v2OrNull(paneUUID?.uuidString),
                        "pane_ref": v2Ref(kind: .pane, uuid: paneUUID),
                        "surface_id": v2OrNull(surfaceUUID?.uuidString),
                        "surface_ref": v2Ref(kind: .surface, uuid: surfaceUUID),
                        "surface_type": v2OrNull(surfaceUUID.flatMap { ws.panels[$0]?.panelType.rawValue }),
                        "is_browser_surface": v2OrNull(surfaceUUID.flatMap { ws.panels[$0]?.panelType == .browser })
                    ]
                } else {
                    focused = [
                        "window_id": v2OrNull(windowId?.uuidString),
                        "window_ref": v2Ref(kind: .window, uuid: windowId)
                    ]
                }
                // c11 (C11H-197): the focused window's name and display.
                focused.merge(v2IdentifyWindowGeometry(windowId)) { current, _ in current }
            }
        }
        // C11H-371: a relayed caller sees the operator's focus only inside its own workspace.
        if let scope = SocketCommandContext.current?.relayReadScope,
           focused["workspace_id"] as? String != scope.workspace.uuidString {
            focused = [:]
        }

        // Optionally validate a caller-provided location (useful for agents calling from inside a surface).
        // C11-491: the panel UUID is the caller's identity. A panel moved since
        // its shell started still reports the old workspace from its
        // environment, so the workspace is only a hint when the panel is found.
        var resolvedCaller: [String: Any]? = nil
        if let callerObj = params["caller"] as? [String: Any] {
            let hintedWorkspaceId = v2UUIDAny(callerObj["workspace_id"])
            let surfaceId = v2UUIDAny(callerObj["panel_id"]) ?? v2UUIDAny(callerObj["surface_id"])
                ?? v2UUIDAny(callerObj["tab_id"])
            v2MainSync {
                let located = surfaceId.flatMap {
                    AppDelegate.shared?.workspaceContainingPanel(panelId: $0, preferredWorkspaceId: hintedWorkspaceId)
                }
                guard let wsId = located?.workspace.id ?? hintedWorkspaceId else { return }
                let callerWorkspaceManager = located?.workspaceManager
                    ?? AppDelegate.shared?.workspaceManagerFor(workspaceId: wsId) ?? workspaceManager
                if let callerWorkspaceManager,
                   let ws = callerWorkspaceManager.workspaces.first(where: { $0.id == wsId }) {
                    let callerWindowId = v2ResolveWindowId(workspaceManager: callerWorkspaceManager)
                    var payload: [String: Any] = [
                        "window_id": v2OrNull(callerWindowId?.uuidString),
                        "window_ref": v2Ref(kind: .window, uuid: callerWindowId),
                        "workspace_id": wsId.uuidString,
                        "workspace_ref": v2Ref(kind: .workspace, uuid: wsId),
                        "root_directory": v2OrNull(ws.rootDirectory)
                    ]

                    if let surfaceId, ws.panels[surfaceId] != nil {
                        let paneUUID = ws.paneId(forPanelId: surfaceId)?.id
                        payload["surface_id"] = surfaceId.uuidString
                        payload["surface_ref"] = v2Ref(kind: .surface, uuid: surfaceId)
                        payload["surface_type"] = v2OrNull(ws.panels[surfaceId]?.panelType.rawValue)
                        payload["is_browser_surface"] = v2OrNull(ws.panels[surfaceId]?.panelType == .browser)
                        payload["pane_id"] = v2OrNull(paneUUID?.uuidString)
                        payload["pane_ref"] = v2Ref(kind: .pane, uuid: paneUUID)
                    } else {
                        payload["surface_id"] = NSNull()
                        payload["surface_ref"] = NSNull()
                        payload["surface_type"] = NSNull()
                        payload["is_browser_surface"] = NSNull()
                        payload["pane_id"] = NSNull()
                        payload["pane_ref"] = NSNull()
                    }
                    // c11 (C11H-197): the caller's window name and display.
                    payload.merge(v2IdentifyWindowGeometry(callerWindowId)) { current, _ in current }
                    resolvedCaller = payload
                }
            }
        }

        return [
            "socket_path": socketPath,
            "focused": focused.isEmpty ? NSNull() : focused,
            "caller": v2OrNull(resolvedCaller)
        ]
    }

    /// True when the nested caller names a panel `workspaceContainingPanel`
    /// can find. A workspace hint alone does not count: without an active
    /// manager, identify still returns a null caller for that case.
    private func v2IdentifyCallerPanelLocated(params: [String: Any]) -> Bool {
        guard let callerObj = params["caller"] as? [String: Any] else { return false }
        let hintedWorkspaceId = v2UUIDAny(callerObj["workspace_id"])
        let surfaceId = v2UUIDAny(callerObj["panel_id"]) ?? v2UUIDAny(callerObj["surface_id"])
            ?? v2UUIDAny(callerObj["tab_id"])
        guard let surfaceId else { return false }
        return v2MainSync {
            AppDelegate.shared?.workspaceContainingPanel(
                panelId: surfaceId,
                preferredWorkspaceId: hintedWorkspaceId
            ) != nil
        }
    }

    private func v2SystemBrand() -> [String: Any] {
        // Bundle info is read from the running process — verifies the built
        // plist, not the source tree. Matches socket threading policy: this
        // is a fast snapshot with no UI mutation.
        let infoDict: [String: Any] = Bundle.main.infoDictionary ?? [:]
        let bundleIdentifier = (Bundle.main.bundleIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (infoDict["CFBundleDisplayName"] as? String) ?? (infoDict["CFBundleName"] as? String) ?? ""
        let bundleName = (infoDict["CFBundleName"] as? String) ?? displayName
        let iconName = (infoDict["CFBundleIconName"] as? String)
            ?? (infoDict["CFBundleIconFile"] as? String)
            ?? "AppIcon"
        let shortVersion = (infoDict["CFBundleShortVersionString"] as? String) ?? ""
        let build = (infoDict["CFBundleVersion"] as? String) ?? ""

        let channel: String
        if bundleIdentifier.contains(".debug") {
            channel = "dev"
        } else if bundleIdentifier.hasSuffix(".nightly") {
            channel = "nightly"
        } else if bundleIdentifier.hasSuffix(".staging") {
            channel = "staging"
        } else {
            channel = "stable"
        }

        var palette: [String: String] = [:]
        for (key, hex) in BrandColors.paletteHex {
            palette[key] = hex
        }

        return [
            "channel": channel,
            "bundle": [
                "identifier": bundleIdentifier,
                "display_name": displayName,
                "name": bundleName,
                "icon_name": iconName,
                "short_version": shortVersion,
                "build": build
            ],
            "palette": palette,
            "accent_hex": BrandColors.goldHex,
            "font_family": BrandColors.fontFamily
        ]
    }

    private func v2SystemTree(params: [String: Any]) -> V2CallResult {
        let workspaceFilter = v2UUID(params, "workspace_id")
        if params["workspace_id"] != nil && workspaceFilter == nil {
            return .err(code: "invalid_params", message: "Missing or invalid workspace_id", data: nil)
        }

        // Resolve scope: explicit `scope` wins, then legacy `all_windows`, then default workspace.
        // Legal scope values: "workspace" | "window" | "all".
        let rawScope = (params["scope"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let scope: String
        if let rawScope, !rawScope.isEmpty {
            switch rawScope {
            case "workspace", "window", "all":
                scope = rawScope
            default:
                return .err(
                    code: "invalid_params",
                    message: "Invalid scope: \(rawScope) (expected workspace|window|all)",
                    data: ["scope": rawScope]
                )
            }
        } else if let legacy = v2Bool(params, "all_windows") {
            scope = legacy ? "all" : "window"
        } else if workspaceFilter != nil {
            scope = "workspace"
        } else {
            scope = "workspace"
        }

        var identifyParams: [String: Any] = [:]
        if let caller = params["caller"] as? [String: Any], !caller.isEmpty {
            identifyParams["caller"] = caller
        }
        let identifyPayload = v2Identify(params: identifyParams)
        let focused = identifyPayload["focused"] as? [String: Any] ?? [:]
        let caller = identifyPayload["caller"] as? [String: Any] ?? [:]
        let focusedWindowId = v2UUIDAny(focused["window_id"]) ?? v2UUIDAny(focused["window_ref"])
        let focusedWorkspaceId = v2UUIDAny(focused["workspace_id"]) ?? v2UUIDAny(focused["workspace_ref"])
        let callerWorkspaceId = v2UUIDAny(caller["workspace_id"]) ?? v2UUIDAny(caller["workspace_ref"])

        var windowNodes: [[String: Any]] = []
        var workspaceFound = (workspaceFilter == nil)

        v2MainSync {
            guard let app = AppDelegate.shared else { return }
            let workspaceMetadata = WorkspaceMetadataStore.shared.readSnapshot()
            let captainProjection = WorkspaceCaptainCoordinator.capture(
                workspaces: app.fleetWorkspaces(), workspaceMetadata: workspaceMetadata)
            let summaries = app.listMainWindowSummaries()
            let defaultWindowId = focusedWindowId ?? summaries.first?.windowId
            // c11 (C11H-197): one display read for every window node.
            let windowGeometry = app.allMainWindowGeometry()

            // Caller-current-workspace lookup for `scope == "workspace"`. Priority:
            //   1. Explicit --workspace (handled below by workspaceFilter branch)
            //   2. Caller env (CMUX_WORKSPACE_ID, propagated via params.caller)
            //   3. Focused workspace
            //   4. Selected workspace of the current window
            let callerScopeWorkspaceId: UUID? = callerWorkspaceId ?? focusedWorkspaceId

            for (windowIndex, summary) in summaries.enumerated() {
                guard let manager = app.workspaceManagerFor(windowId: summary.windowId) else { continue }

                if let workspaceFilter {
                    guard let workspaceIndex = manager.workspaces.firstIndex(where: { $0.id == workspaceFilter }) else {
                        continue
                    }
                    let workspace = manager.workspaces[workspaceIndex]
                    let workspaceNode = v2TreeWorkspaceNode(
                        workspace: workspace,
                        index: workspaceIndex,
                        selected: workspace.id == manager.selectedWorkspaceId,
                        captainProjection: captainProjection,
                        workspaceMetadataSnapshot: workspaceMetadata
                    )
                    windowNodes = [
                        v2TreeWindowNode(
                            summary: summary,
                            index: windowIndex,
                            workspaceNodes: [workspaceNode],
                            geometry: windowGeometry[summary.windowId],
                            captainProjection: captainProjection
                        )
                    ]
                    workspaceFound = true
                    break
                }

                switch scope {
                case "all":
                    let workspaceNodesForWindow = manager.workspaces.enumerated().map { workspaceIndex, workspace in
                        v2TreeWorkspaceNode(
                            workspace: workspace,
                            index: workspaceIndex,
                            selected: workspace.id == manager.selectedWorkspaceId,
                            captainProjection: captainProjection,
                            workspaceMetadataSnapshot: workspaceMetadata
                        )
                    }
                    windowNodes.append(
                        v2TreeWindowNode(
                            summary: summary,
                            index: windowIndex,
                            workspaceNodes: workspaceNodesForWindow,
                            geometry: windowGeometry[summary.windowId],
                            captainProjection: captainProjection
                        )
                    )

                case "window":
                    if summary.windowId != defaultWindowId { continue }
                    let workspaceNodesForWindow = manager.workspaces.enumerated().map { workspaceIndex, workspace in
                        v2TreeWorkspaceNode(
                            workspace: workspace,
                            index: workspaceIndex,
                            selected: workspace.id == manager.selectedWorkspaceId,
                            captainProjection: captainProjection,
                            workspaceMetadataSnapshot: workspaceMetadata
                        )
                    }
                    windowNodes.append(
                        v2TreeWindowNode(
                            summary: summary,
                            index: windowIndex,
                            workspaceNodes: workspaceNodesForWindow,
                            geometry: windowGeometry[summary.windowId],
                            captainProjection: captainProjection
                        )
                    )

                case "workspace":
                    // Find the caller's current workspace; only include the window that owns it.
                    let target: UUID? = callerScopeWorkspaceId ?? manager.selectedWorkspaceId
                    guard let targetId = target,
                          let workspaceIndex = manager.workspaces.firstIndex(where: { $0.id == targetId }) else {
                        continue
                    }
                    let workspace = manager.workspaces[workspaceIndex]
                    let workspaceNode = v2TreeWorkspaceNode(
                        workspace: workspace,
                        index: workspaceIndex,
                        selected: workspace.id == manager.selectedWorkspaceId,
                        captainProjection: captainProjection,
                        workspaceMetadataSnapshot: workspaceMetadata
                    )
                    windowNodes = [
                        v2TreeWindowNode(
                            summary: summary,
                            index: windowIndex,
                            workspaceNodes: [workspaceNode],
                            geometry: windowGeometry[summary.windowId],
                            captainProjection: captainProjection
                        )
                    ]
                    return  // Only one workspace per "workspace" scope; exit the v2MainSync closure.

                default:
                    continue
                }
            }
        }

        // C11H-371: a relayed tree's window names no other workspace.
        if let scope = SocketCommandContext.current?.relayReadScope {
            windowNodes = windowNodes.map { Self.relayScopedTreeWindow($0, scope: scope) }
        }

        if let workspaceFilter, !workspaceFound {
            return .err(
                code: "not_found",
                message: "Workspace not found",
                data: [
                    "workspace_id": workspaceFilter.uuidString,
                    "workspace_ref": v2Ref(kind: .workspace, uuid: workspaceFilter)
                ]
            )
        }

        return .ok([
            "active": focused.isEmpty ? (NSNull() as Any) : focused,
            "caller": caller.isEmpty ? (NSNull() as Any) : caller,
            "scope": scope,
            "windows": windowNodes
        ])
    }

    /// C11H-371: a tree window node cut to the relayed caller's workspace:
    /// the operator's selection elsewhere, the sidebar order and the groups
    /// would each name the window's other workspaces.
    nonisolated static func relayScopedTreeWindow(_ node: [String: Any], scope: C11RelayPolicy.ReadScope) -> [String: Any] {
        var node = node
        let own = scope.workspace.uuidString
        if node["selected_workspace_id"] as? String != own {
            node["selected_workspace_id"] = NSNull()
            node["selected_workspace_ref"] = NSNull()
        }
        node["workspace_groups"] = [[String: Any]]()
        node["root_order"] = ((node["root_order"] as? [[String: Any]]) ?? []).filter { $0["id"] as? String == own }
        return node
    }

    /// C11-131 `app.restart` — clean-shutdown choreography then relaunch.
    /// `no_resume` restores layout without typing resume commands into panes.
    ///
    /// Main-actor handling is intentional: it mutates app lifecycle state
    /// (suspend refs, snapshot, sentinel, terminate). The reply flushes
    /// before the deferred `NSApp.terminate` fires. This verb does not steal
    /// focus beyond the operator's explicit restart intent.
    private func v2AppRestart(params: [String: Any]) -> V2CallResult {
        let noResume = (params["no_resume"] as? Bool) ?? false
        var dispatched = false
        v2MainSync {
            guard let app = AppDelegate.shared else { return }
            app.performCleanRestart(resume: !noResume)
            dispatched = true
        }
        guard dispatched else {
            return .err(code: "app_restart_failed",
                        message: "AppDelegate unavailable", data: nil)
        }
        return .ok(["ok": true, "resume": !noResume])
    }

    private func v2AppFocusOverride(params: [String: Any]) -> V2CallResult {
        // Accept either:
        // - state: "active" | "inactive" | "clear"
        // - focused: true/false/null
        if let state = v2String(params, "state")?.lowercased() {
            switch state {
            case "active":
                AppFocusState.overrideIsFocused = true
            case "inactive":
                AppFocusState.overrideIsFocused = false
            case "clear", "none":
                AppFocusState.overrideIsFocused = nil
            default:
                return .err(code: "invalid_params", message: "Invalid state (active|inactive|clear)", data: ["state": state])
            }
        } else if params.keys.contains("focused") {
            if let focused = v2Bool(params, "focused") {
                AppFocusState.overrideIsFocused = focused
            } else {
                AppFocusState.overrideIsFocused = nil
            }
        } else {
            return .err(code: "invalid_params", message: "Missing state or focused", data: nil)
        }

        let overrideVal: Any = v2OrNull(AppFocusState.overrideIsFocused.map { $0 as Any })
        return .ok(["override": overrideVal])
    }

    private func v2AppSimulateActive() -> V2CallResult {
        v2MainSync {
            AppDelegate.shared?.applicationDidBecomeActive(
                Notification(name: NSApplication.didBecomeActiveNotification)
            )
        }
        return .ok([:])
    }
}
