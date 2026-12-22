import AppKit
import Carbon.HIToolbox
import CryptoKit
import Foundation
import Bonsplit
import WebKit

// C11-159: per-domain socket handler unit extracted verbatim from
// TerminalController.swift. Mechanical relocation, zero behavior change.
// debug.terminals and the worker-routed debug.portal.snapshot are available
// in Release. Other debug methods remain DEBUG-only.
extension TerminalController {
    /// v2 dispatch slice for the `debug.*` domain. Preserves the original
    /// Portal snapshots use the socket-worker route; terminals are available here in Release.
    func v2DispatchDebug(_ method: String, id: Any?, params: [String: Any]) -> String {
        switch method {
        case "debug.terminals":
            return v2Result(id: id, self.v2DebugTerminals(params: params))
#if DEBUG
        case "debug.notification.open":
            return v2Result(id: id, self.v2DebugOpenNotification(params: params))
        case "debug.session.save_and_load":
            return v2Result(id: id, self.v2DebugSessionSaveAndLoad(params: params))
        case "debug.shortcut.set":
            return v2Result(id: id, self.v2DebugShortcutSet(params: params))
        case "debug.shortcut.simulate":
            return v2Result(id: id, self.v2DebugShortcutSimulate(params: params))
        case "debug.type":
            return v2Result(id: id, self.v2DebugType(params: params))
        case "debug.terminal.operator_keys":
            return v2Result(id: id, self.v2DebugTerminalOperatorKeys(params: params))
        case "debug.terminal.layer_probe":
            return v2Result(id: id, v2MainSync {
                guard let panelId = v2UUID(params, "tab_id") ?? v2UUID(params, "surface_id"),
                      let located = AppDelegate.shared?.workspaceContainingPanel(
                        panelId: panelId, preferredWorkspaceId: nil
                      ), let terminal = located.workspace.panels[panelId] as? TerminalPanel else {
                    return .err(code: "not_found", message: "Terminal panel not found", data: nil)
                }
                return .ok(terminal.surface.debugLayerContentsProbe())
            })
        case "debug.terminal.frame_watch":
            // Main: reads layer contents and arms a main-run-loop timer.
            return v2Result(id: id, v2MainSync {
                var targets: [(String, TerminalSurface)] = []
                for ref in v2StringArray(params, "surface_ids") ?? [] {
                    guard let panelId = UUID(uuidString: ref) ?? v2ResolveHandleRef(ref),
                          let located = AppDelegate.shared?.workspaceContainingPanel(
                            panelId: panelId, preferredWorkspaceId: nil
                          ), let terminal = located.workspace.panels[panelId] as? TerminalPanel else {
                        return .err(code: "not_found", message: "Terminal panel not found: \(ref)", data: nil)
                    }
                    targets.append((ref, terminal.surface))
                }
                guard !targets.isEmpty else {
                    return .err(code: "invalid_params", message: "surface_ids is required", data: nil)
                }
                return .ok(DebugFrameWatch.shared.arm(
                    targets,
                    stallAfterSelectionMs: v2Int(params, "stall_after_select_ms") ?? 0,
                    timeoutMs: v2Int(params, "timeout_ms") ?? 10_000
                ))
            })
        case "debug.terminal.frame_watch_read":
            return v2Result(id: id, v2MainSync { .ok(DebugFrameWatch.shared.read()) })
        case "debug.terminal.scroll_viewport":
            return v2Result(id: id, self.v2DebugTerminalScrollViewport(params: params))
        case "debug.terminal.runtime_start_hold":
            return v2Result(id: id, v2MainSync {
                guard let panelId = v2UUID(params, "tab_id") ?? v2UUID(params, "surface_id"),
                      let located = AppDelegate.shared?.workspaceContainingPanel(
                        panelId: panelId, preferredWorkspaceId: v2UUID(params, "workspace_id")
                      ), let terminal = located.workspace.panels[panelId] as? TerminalPanel else {
                    return .err(code: "not_found", message: "Terminal panel not found", data: nil)
                }
                let fixture: TerminalPanel
                if v2Bool(params, "create") == true {
                    // Create and hold on this same main turn, before the normal
                    // eager-load callbacks can start the new fixture runtime.
                    guard let pane = located.workspace.paneId(forPanelId: panelId),
                          let created = PanelLineage.shared.withCreator(v2UUID(params, "caller_panel_id"), operation: {
                              located.workspace.newTerminalSurface(inPane: pane, focus: false)
                          }) else {
                        return .err(code: "internal_error", message: String(
                            localized: "socket.debug.runtime_hold_create",
                            defaultValue: "Failed to create the fixture terminal panel."
                        ), data: nil)
                    }
                    fixture = created
                } else {
                    fixture = terminal
                }
                let hold = v2Bool(params, "hold") ?? (v2Bool(params, "hold_flush") == nil)
                guard fixture.surface.debugHoldRuntimeStart(hold) else {
                    return .err(code: "invalid_state", message: String(
                        localized: "socket.debug.runtime_hold_attached",
                        defaultValue: "The terminal runtime is already attached."
                    ), data: nil)
                }
                if let holdFlush = v2Bool(params, "hold_flush") {
                    fixture.surface.debugHoldPendingFlush(holdFlush)
                }
                return .ok(["held": hold, "maximum_seconds": 10, "panel_id": fixture.id.uuidString])
            })
        case "debug.feed_answer.hold_after_paste":
            return v2Result(id: id, self.v2DebugFeedAnswerHoldAfterPaste(params: params))
        case "debug.mailbox.refuse_return_check":
            return v2Result(id: id, self.v2DebugMailboxRefuseReturnCheck(params: params))
        case "debug.app.activate":
            return v2Result(id: id, self.v2DebugActivateApp())
        case "debug.command_palette.toggle":
            return v2Result(id: id, self.v2DebugToggleCommandPalette(params: params))
        case "debug.command_palette.rename_panel.open":
            return v2Result(id: id, self.v2DebugOpenCommandPaletteRenamePanelInput(params: params))
        case "debug.command_palette.visible":
            return v2Result(id: id, self.v2DebugCommandPaletteVisible(params: params))
        case "debug.command_palette.selection":
            return v2Result(id: id, self.v2DebugCommandPaletteSelection(params: params))
        case "debug.command_palette.results":
            return v2Result(id: id, self.v2DebugCommandPaletteResults(params: params))
        case "debug.command_palette.rename_input.interact":
            return v2Result(id: id, self.v2DebugCommandPaletteRenameInputInteraction(params: params))
        case "debug.command_palette.rename_input.delete_backward":
            return v2Result(id: id, self.v2DebugCommandPaletteRenameInputDeleteBackward(params: params))
        case "debug.command_palette.rename_input.selection":
            return v2Result(id: id, self.v2DebugCommandPaletteRenameInputSelection(params: params))
        case "debug.command_palette.rename_input.select_all":
            return v2Result(id: id, self.v2DebugCommandPaletteRenameInputSelectAll(params: params))
        case "debug.browser.address_bar_focused":
            return v2Result(id: id, self.v2DebugBrowserAddressBarFocused(params: params))
        case "debug.browser.favicon":
            return v2Result(id: id, self.v2DebugBrowserFavicon(params: params))
        case "debug.browser.simulate_web_content_termination":
            // Main-thread lookup is necessary for WKWebView identity. Recovery
            // itself is queued by the tab, outside this synchronous socket hop.
            return v2Result(id: id, v2BrowserWithPanel(params: params) { _, _, _, browserPanel in
                .ok(["scheduled": browserPanel.debugSimulateWebContentProcessTermination()])
            })
        case "debug.sidebar.visible":
            return v2Result(id: id, self.v2DebugSidebarVisible(params: params))
        case "debug.terminal.is_focused":
            return v2Result(id: id, self.v2DebugIsTerminalFocused(params: params))
        case "debug.terminal.read_text":
            return v2Result(id: id, self.v2DebugReadTerminalText(params: params))
        case "debug.terminal.render_stats":
            return v2Result(id: id, self.v2DebugRenderStats(params: params))
        case "debug.layout":
            return v2Result(id: id, self.v2DebugLayout())
        case "debug.portal.stats":
            return v2Result(id: id, self.v2DebugPortalStats())
        case "debug.bonsplit_underflow.count":
            return v2Result(id: id, self.v2DebugBonsplitUnderflowCount())
        case "debug.bonsplit_underflow.reset":
            return v2Result(id: id, self.v2DebugResetBonsplitUnderflowCount())
        case "debug.empty_area.count":
            return v2Result(id: id, self.v2DebugEmptyPanelCount())
        case "debug.empty_area.reset":
            return v2Result(id: id, self.v2DebugResetEmptyPanelCount())
        case "debug.notification.focus":
            return v2Result(id: id, self.v2DebugFocusNotification(params: params))
        case "debug.flash.count":
            return v2Result(id: id, self.v2DebugFlashCount(params: params))
        case "debug.flash.reset":
            return v2Result(id: id, self.v2DebugResetFlashCounts())
        case "debug.panel_snapshot":
            return v2Result(id: id, self.v2DebugPanelSnapshot(params: params))
        case "debug.panel_snapshot.reset":
            return v2Result(id: id, self.v2DebugPanelSnapshotReset(params: params))
        case "debug.window.screenshot":
            return v2Result(id: id, self.v2DebugScreenshot(params: params))
        case "debug.panel_sheet.open":
            return v2Result(id: id, self.v2DebugPanelSheetOpen(params: params))
        case "debug.panel_rail.open":
            return v2Result(id: id, self.v2DebugPanelRailOpen(params: params))
        case "debug.panel_strip.scroll":
            return v2Result(id: id, self.v2DebugPanelStripScroll(params: params))
        case "debug.panel_sheet.hover":
            return v2Result(id: id, self.v2DebugPanelSheetHover(params: params))
        case "debug.panel_sheet.motion_scale":
            let scale = debugDouble(params, "scale") ?? 1
            v2MainSync { BonsplitDebug.tabSheetMotionScale = scale }
            return v2Result(id: id, .ok(["scale": scale]))
        case "debug.panel_sheet.detail":
            return v2Result(id: id, self.v2DebugPanelSheetDetail(params: params))
        case "debug.session.round_trip":
            return v2Result(id: id, self.v2DebugSessionRoundTrip(params: params))
        case "debug.session.round_trip_workspaces":
            return v2Result(id: id, self.v2DebugSessionRoundTripWorkspaces(params: params))
#endif
        default:
            return v2Error(id: id, code: "method_not_found", message: "Unknown method")
        }
    }

    private func v2DebugTerminals(params _: [String: Any]) -> V2CallResult {
        var payload: [String: Any]?

        v2MainSync {
            guard let app = AppDelegate.shared else { return }

            struct MappedTerminalLocation {
                let windowIndex: Int
                let windowId: UUID
                let window: NSWindow?
                let workspaceIndex: Int
                let workspaceSelected: Bool
                let workspace: Workspace
                let terminalPanel: TerminalPanel
                let paneId: PaneID?
                let paneIndex: Int?
                let surfaceIndex: Int
                let selectedInPane: Bool?
                let bonsplitTabId: TabID?
            }

            func nonEmpty(_ raw: String?) -> String? {
                guard let raw else { return nil }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }

            func rectPayload(_ rect: CGRect) -> [String: Double] {
                [
                    "x": Double(rect.origin.x),
                    "y": Double(rect.origin.y),
                    "width": Double(rect.size.width),
                    "height": Double(rect.size.height)
                ]
            }

            func objectPointerString(_ object: AnyObject?) -> String {
                guard let object else { return "nil" }
                return String(describing: Unmanaged.passUnretained(object).toOpaque())
            }

            func ghosttyPointerString(_ surface: ghostty_surface_t?) -> String {
                guard let surface else { return "nil" }
                return String(describing: surface)
            }

            func className(_ object: AnyObject?) -> String? {
                guard let object else { return nil }
                return String(describing: type(of: object))
            }

            let iso8601Formatter = ISO8601DateFormatter()
            let now = Date()

            func iso8601String(_ date: Date?) -> String? {
                guard let date else { return nil }
                return iso8601Formatter.string(from: date)
            }

            func ageSeconds(since date: Date?) -> Double? {
                guard let date else { return nil }
                return (now.timeIntervalSince(date) * 1000).rounded() / 1000
            }

            @MainActor
            func superviewClassChain(for view: NSView, limit: Int = 8) -> [String] {
                var chain: [String] = [String(describing: type(of: view))]
                var currentSuperview = view.superview
                while chain.count < limit, let nextSuperview = currentSuperview {
                    chain.append(String(describing: type(of: nextSuperview)))
                    currentSuperview = nextSuperview.superview
                }
                if currentSuperview != nil {
                    chain.append("...")
                }
                return chain
            }

            let windows = app.scriptableMainWindows()
            let windowIndexById = Dictionary(
                uniqueKeysWithValues: windows.enumerated().map { ($0.element.windowId, $0.offset) }
            )

            @MainActor
            func resolvedWindowMetadata(for window: NSWindow?) -> (windowId: UUID?, windowIndex: Int?) {
                guard let window else { return (nil, nil) }

                if let match = windows.enumerated().first(where: { _, state in
                    guard let stateWindow = state.window else { return false }
                    return stateWindow === window || stateWindow.windowNumber == window.windowNumber
                }) {
                    return (match.element.windowId, match.offset)
                }

                guard let raw = window.identifier?.rawValue else { return (nil, nil) }
                let prefix = "cmux.main."
                guard raw.hasPrefix(prefix),
                      let parsedWindowId = UUID(uuidString: String(raw.dropFirst(prefix.count))) else {
                    return (nil, nil)
                }
                return (parsedWindowId, windowIndexById[parsedWindowId])
            }

            var mappedLocations: [ObjectIdentifier: MappedTerminalLocation] = [:]
            for (windowIndex, state) in windows.enumerated() {
                let workspaceManager = state.workspaceManager
                for (workspaceIndex, workspace) in workspaceManager.workspaces.enumerated() {
                    let paneIndexById = Dictionary(
                        uniqueKeysWithValues: workspace.bonsplitController.allPaneIds.enumerated().map {
                            ($0.element.id, $0.offset)
                        }
                    )
                    var selectedInPaneByPanelId: [UUID: Bool] = [:]
                    for paneId in workspace.bonsplitController.allPaneIds {
                        let selectedBonsplitTab = workspace.bonsplitController.selectedTab(inPane: paneId)
                        for bonsplitTab in workspace.bonsplitController.tabs(inPane: paneId) {
                            guard let panelId = workspace.tabIdFromBonsplitTabId(bonsplitTab.id) else { continue }
                            selectedInPaneByPanelId[panelId] = (bonsplitTab.id == selectedBonsplitTab?.id)
                        }
                    }

                    for (surfaceIndex, panel) in orderedPanels(in: workspace).enumerated() {
                        guard let terminalTab = panel as? TerminalPanel else { continue }
                        mappedLocations[ObjectIdentifier(terminalTab.surface)] = MappedTerminalLocation(
                            windowIndex: windowIndex,
                            windowId: state.windowId,
                            window: state.window,
                            workspaceIndex: workspaceIndex,
                            workspaceSelected: workspace.id == workspaceManager.selectedWorkspaceId,
                            workspace: workspace,
                            terminalPanel: terminalTab,
                            paneId: workspace.paneId(forPanelId: terminalTab.id),
                            paneIndex: workspace.paneId(forPanelId: terminalTab.id).flatMap { paneIndexById[$0.id] },
                            surfaceIndex: surfaceIndex,
                            selectedInPane: selectedInPaneByPanelId[terminalTab.id],
                            bonsplitTabId: workspace.bonsplitTabIdFromTabId(terminalTab.id)
                        )
                    }
                }
            }

            let surfaces = TerminalSurfaceRegistry.shared.allSurfaces()
            let terminals: [[String: Any]] = surfaces.enumerated().map { index, terminalSurface in
                let mapped = mappedLocations[ObjectIdentifier(terminalSurface)]
                let hostedView = terminalSurface.hostedView
                let hostedWindow = mapped?.window ?? terminalSurface.uiWindow
                let fallbackWindowMetadata = resolvedWindowMetadata(for: hostedWindow)
                let resolvedWindowId = mapped?.windowId ?? fallbackWindowMetadata.windowId
                let resolvedWindowIndex = mapped?.windowIndex ?? fallbackWindowMetadata.windowIndex
                let workspace = mapped?.workspace
                let panelId = mapped?.terminalPanel.id ?? terminalSurface.id
                let portalState = hostedView.portalBindingGuardState()
                let portalHostLease = terminalSurface.debugPortalHostLease()
                let gitBranchState = workspace?.panelGitBranches[panelId]
                let listeningPorts = (workspace?.panelListeningPorts[panelId] ?? []).sorted()
                let title = workspace?.panelTitle(panelId: panelId)
                let paneId = mapped?.paneId
                let treeVisible = mapped?.bonsplitTabId != nil && paneId != nil
                let ttyName = workspace?.panelTTYNames[panelId]
                let currentDirectory = nonEmpty(workspace?.panelDirectories[panelId] ?? mapped?.terminalPanel.directory)
                let teardownRequest = terminalSurface.debugTeardownRequest()
                let lastKnownWorkspaceId = terminalSurface.debugLastKnownWorkspaceId()

                var item: [String: Any] = [
                    "index": index,
                    "mapped": mapped != nil,
                    "tree_visible": treeVisible,
                    "window_index": v2OrNull(resolvedWindowIndex),
                    "window_id": v2OrNull(resolvedWindowId?.uuidString),
                    "window_ref": v2Ref(kind: .window, uuid: resolvedWindowId),
                    "window_number": v2OrNull(hostedWindow?.windowNumber),
                    "window_key": hostedWindow?.isKeyWindow ?? false,
                    "window_main": hostedWindow?.isMainWindow ?? false,
                    "window_visible": hostedWindow?.isVisible ?? false,
                    "window_occluded": hostedWindow.map { !$0.occlusionState.contains(.visible) } ?? false,
                    "window_identifier": v2OrNull(hostedWindow?.identifier?.rawValue),
                    "window_title": v2OrNull(nonEmpty(hostedWindow?.title)),
                    "window_class": v2OrNull(className(hostedWindow)),
                    "window_delegate_class": v2OrNull(className(hostedWindow?.delegate as AnyObject?)),
                    "window_controller_class": v2OrNull(className(hostedWindow?.windowController)),
                    "window_level": v2OrNull(hostedWindow?.level.rawValue),
                    "window_frame": hostedWindow.map { rectPayload($0.frame) } ?? NSNull(),
                    "workspace_index": v2OrNull(mapped?.workspaceIndex),
                    "workspace_id": v2OrNull(workspace?.id.uuidString),
                    "workspace_ref": v2Ref(kind: .workspace, uuid: workspace?.id),
                    "workspace_title": v2OrNull(workspace?.title),
                    "workspace_selected": v2OrNull(mapped?.workspaceSelected),
                    "pane_index": v2OrNull(mapped?.paneIndex),
                    "pane_id": v2OrNull(paneId?.id.uuidString),
                    "pane_ref": v2Ref(kind: .pane, uuid: paneId?.id),
                    "surface_index": v2OrNull(mapped?.surfaceIndex),
                    "surface_index_in_pane": v2OrNull(workspace?.indexInPane(forPanelId: panelId)),
                    "surface_id": panelId.uuidString,
                    "surface_ref": v2Ref(kind: .surface, uuid: panelId),
                    "surface_title": v2OrNull(title),
                    "surface_focused": v2OrNull(workspace.map { panelId == $0.focusedPanelId }),
                    "surface_selected_in_pane": v2OrNull(mapped?.selectedInPane),
                    "surface_pinned": v2OrNull(workspace.map { $0.isPanelPinned(panelId) }),
                    "surface_context": terminalSurface.debugSurfaceContextLabel(),
                    "surface_created_at": v2OrNull(iso8601String(terminalSurface.debugCreatedAt())),
                    "surface_age_seconds": v2OrNull(ageSeconds(since: terminalSurface.debugCreatedAt())),
                    "runtime_surface_created_at": v2OrNull(iso8601String(terminalSurface.debugRuntimeSurfaceCreatedAt())),
                    "runtime_surface_age_seconds": v2OrNull(ageSeconds(since: terminalSurface.debugRuntimeSurfaceCreatedAt())),
                    "bonsplit_tab_id": v2OrNull(mapped?.bonsplitTabId?.uuid.uuidString),
                    "terminal_object_ptr": objectPointerString(terminalSurface),
                    "ghostty_surface_ptr": ghosttyPointerString(terminalSurface.surface),
                    "runtime_surface_ready": terminalSurface.surface != nil,
                    "hosted_view_ptr": objectPointerString(hostedView),
                    "hosted_view_class": className(hostedView) ?? "nil",
                    "hosted_view_in_window": terminalSurface.isViewInWindow,
                    "hosted_view_in_headless_bootstrap_window": terminalSurface.isHeadlessStartupWindow(hostedView.window),
                    "hosted_view_has_superview": hostedView.superview != nil,
                    "hosted_view_hidden": hostedView.isHidden,
                    "hosted_view_hidden_or_ancestor_hidden": hostedView.isHiddenOrHasHiddenAncestor,
                    "hosted_view_alpha": hostedView.alphaValue,
                    "hosted_view_visible_in_ui": hostedView.debugPortalVisibleInUI,
                    "hosted_view_superview_chain": superviewClassChain(for: hostedView),
                    "surface_view_first_responder": hostedView.isSurfaceViewFirstResponder(),
                    "hosted_view_frame": rectPayload(hostedView.frame),
                    "hosted_view_bounds": rectPayload(hostedView.bounds),
                    "hosted_view_frame_in_window": rectPayload(hostedView.debugPortalFrameInWindow),
                    "portal_binding_state": portalState.state,
                    "portal_binding_generation": v2OrNull(portalState.generation),
                    "portal_host_id": v2OrNull(portalHostLease.hostId),
                    "portal_host_in_window": v2OrNull(portalHostLease.inWindow),
                    "portal_host_area": v2OrNull(portalHostLease.area.map(Double.init)),
                    "tty": v2OrNull(ttyName),
                    "current_directory": v2OrNull(currentDirectory),
                    "requested_working_directory": v2OrNull(nonEmpty(terminalSurface.requestedWorkingDirectory)),
                    "initial_command": v2OrNull(nonEmpty(terminalSurface.debugInitialCommand())),
                    "git_branch": v2OrNull(nonEmpty(gitBranchState?.branch)),
                    "git_dirty": v2OrNull(gitBranchState?.isDirty),
                    "listening_ports": listeningPorts,
                    "key_state_indicator": v2OrNull(nonEmpty(terminalSurface.currentKeyStateIndicatorText)),
                    "last_known_workspace_id": lastKnownWorkspaceId.uuidString,
                    "last_known_workspace_ref": v2Ref(kind: .workspace, uuid: lastKnownWorkspaceId),
                    "teardown_requested": teardownRequest.requestedAt != nil,
                    "teardown_requested_at": v2OrNull(iso8601String(teardownRequest.requestedAt)),
                    "teardown_requested_age_seconds": v2OrNull(ageSeconds(since: teardownRequest.requestedAt)),
                    "teardown_requested_reason": v2OrNull(nonEmpty(teardownRequest.reason))
                ]

                if title == nil, let fallbackTitle = mapped?.terminalPanel.displayTitle, !fallbackTitle.isEmpty {
                    item["surface_title"] = fallbackTitle
                }
                return item
            }

            payload = [
                "count": terminals.count,
                "terminals": terminals
            ]
        }

        guard let payload else {
            return .err(code: "unavailable", message: "AppDelegate not available", data: nil)
        }
        return .ok(payload)
    }

#if DEBUG
    private func v2DebugFeedAnswerHoldAfterPaste(params: [String: Any]) -> V2CallResult {
        guard let workspaceID = v2UUID(params, "workspace_id"),
              let panelID = v2UUID(params, FeedPanelParam.key(in: params)),
              let holdMilliseconds = v2Int(params, "hold_ms"),
              (1...5_000).contains(holdMilliseconds) else {
            return .err(code: "invalid_params", message: "workspace_id, panel_id, and hold_ms (1...5000) are required", data: nil)
        }
        return v2MainSync {
            guard let located = AppDelegate.shared?.workspaceContainingPanel(
                panelId: panelID, preferredWorkspaceId: workspaceID
            ), located.workspace.panels[panelID] is TerminalPanel else {
                return .err(code: "not_found", message: "Terminal panel not found", data: nil)
            }
            guard FeedAnswerDebugHold.shared.arm(panelID: panelID, milliseconds: holdMilliseconds) else {
                return .err(code: "invalid_state", message: "A feed-answer hold is already armed", data: nil)
            }
            return .ok(["armed": true, "panel_id": panelID.uuidString, "hold_ms": holdMilliseconds])
        }
    }

    /// C11-710: the next mailbox doorbell typed into this panel has the check before its Return answer no, so
    /// its Return is withheld. One shot; a new arming replaces one no ring consumed. Debug builds only.
    private func v2DebugMailboxRefuseReturnCheck(params: [String: Any]) -> V2CallResult {
        guard let workspaceID = v2UUID(params, "workspace_id"),
              let panelID = v2UUID(params, FeedPanelParam.key(in: params)) else {
            return .err(code: "invalid_params", message: "workspace_id and panel_id are required", data: nil)
        }
        return v2MainSync {
            guard let located = AppDelegate.shared?.workspaceContainingPanel(
                panelId: panelID, preferredWorkspaceId: workspaceID
            ), located.workspace.panels[panelID] is TerminalPanel else {
                return .err(code: "not_found", message: "Terminal panel not found", data: nil)
            }
            // C11-748: `"check": "line_not_shown"` forces the no of a line the check never saw.
            let unseen = (params["check"] as? String) == "line_not_shown"
            MailboxDoorbellDebugRefusal.shared.arm(panelID: panelID, unseen: unseen)
            return .ok(["armed": true, "panel_id": panelID.uuidString, "check": MailboxDoorbellDebugRefusal.shared.reason])
        }
    }
#endif

#if DEBUG
    /// DEBUG-only: force an on-disk session snapshot round-trip through
    /// `SurfaceMetadataStore` so `tests_v2/test_metadata_persistence.py`
    /// can prove real disk persistence (not just in-memory encode/decode).
    ///
    /// Phase 1 conceptually had `debug.session.round_trip` but it was not
    /// merged to main; Phase 2's persistence work is the first on-disk
    /// round-trip to need this harness. Gated `#if DEBUG` — not part of
    /// the supported socket API surface.
    private func v2DebugSessionSaveAndLoad(params _: [String: Any]) -> V2CallResult {
        var success = false
        v2MainSync {
            guard let app = AppDelegate.shared else { return }
            success = app.debugForceMetadataSaveAndLoad()
        }
        if success {
            return .ok(["ok": true])
        }
        return .err(code: "debug_save_and_load_failed",
                    message: "debugForceMetadataSaveAndLoad returned false", data: nil)
    }

    private func v2DebugShortcutSet(params: [String: Any]) -> V2CallResult {
        guard let name = v2String(params, "name"),
              let combo = v2String(params, "combo") else {
            return .err(code: "invalid_params", message: "Missing name/combo", data: nil)
        }
        let resp = setShortcut("\(name) \(combo)")
        return resp == "OK"
            ? .ok([:])
            : .err(code: "internal_error", message: resp, data: nil)
    }

    private func v2DebugShortcutSimulate(params: [String: Any]) -> V2CallResult {
        guard let combo = v2String(params, "combo") else {
            return .err(code: "invalid_params", message: "Missing combo", data: nil)
        }
        let resp = simulateShortcut(combo)
        return resp == "OK"
            ? .ok([:])
            : .err(code: "internal_error", message: resp, data: nil)
    }

    private func v2DebugType(params: [String: Any]) -> V2CallResult {
        guard let text = params["text"] as? String else {
            return .err(code: "invalid_params", message: "Missing text", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "No window", data: nil)
        v2MainSync {
            guard let window = NSApp.keyWindow
                ?? NSApp.mainWindow
                ?? NSApp.windows.first(where: { $0.isVisible })
                ?? NSApp.windows.first else {
                result = .err(code: "not_found", message: "No window", data: nil)
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            guard let fr = window.firstResponder else {
                result = .err(code: "not_found", message: "No first responder", data: nil)
                return
            }
            if let client = fr as? NSTextInputClient {
                client.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                result = .ok([:])
                return
            }
            (fr as? NSResponder)?.insertText(text)
            result = .ok([:])
        }
        return result
    }

    /// Drives a terminal tab's real keyDown path as operator input without
    /// activating c11 (`TerminalSurface.debugSimulateOperatorKeys`).
    private func v2DebugTerminalOperatorKeys(params: [String: Any]) -> V2CallResult {
        guard let text = params["text"] as? String else {
            return .err(code: "invalid_params", message: "Missing text", data: nil)
        }
        guard let panelId = v2UUID(params, "tab_id") ?? v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid panel_id", data: nil)
        }
        return v2MainSync {
            guard let located = AppDelegate.shared?.workspaceContainingPanel(
                panelId: panelId,
                preferredWorkspaceId: nil
            ), let terminal = located.workspace.panels[panelId] as? TerminalPanel else {
                return .err(code: "not_found", message: "Terminal panel not found", data: nil)
            }
            let delivered = terminal.surface.debugSimulateOperatorKeys(text)
            guard delivered > 0 else {
                return .err(code: "unavailable", message: "Panel has no window to deliver keys to", data: nil)
            }
            return .ok(["delivered": delivered])
        }
    }

    /// Test seam (`debug.terminal.scroll_viewport`): move a terminal's viewport by
    /// `lines` (negative scrolls up into scrollback) through the same Ghostty
    /// binding action a scroll gesture ends in, so a scrolled-away viewport can be
    /// produced without a pointer. Moves no focus and activates nothing.
    private func v2DebugTerminalScrollViewport(params: [String: Any]) -> V2CallResult {
        guard let lines = v2Int(params, "lines") else {
            return .err(code: "invalid_params", message: "Missing lines", data: nil)
        }
        guard let panelId = v2UUID(params, "tab_id") ?? v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid panel_id", data: nil)
        }
        return v2MainSync {
            guard let located = AppDelegate.shared?.workspaceContainingPanel(
                panelId: panelId,
                preferredWorkspaceId: nil
            ), let terminal = located.workspace.panels[panelId] as? TerminalPanel else {
                return .err(code: "not_found", message: "Terminal panel not found", data: nil)
            }
            guard terminal.surface.performBindingAction("scroll_page_lines:\(lines)") else {
                return .err(code: "unavailable", message: "Panel has no live surface to scroll", data: nil)
            }
            return .ok(["lines": lines])
        }
    }

    private func v2DebugActivateApp() -> V2CallResult {
        let resp = activateApp()
        return resp == "OK" ? .ok([:]) : .err(code: "internal_error", message: resp, data: nil)
    }

    private func v2DebugToggleCommandPalette(params: [String: Any]) -> V2CallResult {
        let requestedWindowId = v2UUID(params, "window_id")
        var result: V2CallResult = .ok([:])
        v2MainSync {
            let targetWindow: NSWindow?
            if let requestedWindowId {
                guard let window = AppDelegate.shared?.mainWindow(for: requestedWindowId) else {
                    result = .err(
                        code: "not_found",
                        message: "Window not found",
                        data: ["window_id": requestedWindowId.uuidString, "window_ref": v2Ref(kind: .window, uuid: requestedWindowId)]
                    )
                    return
                }
                targetWindow = window
            } else {
                targetWindow = NSApp.keyWindow ?? NSApp.mainWindow
            }
            NotificationCenter.default.post(name: .commandPaletteToggleRequested, object: targetWindow)
        }
        return result
    }

    private func v2DebugOpenCommandPaletteRenamePanelInput(params: [String: Any]) -> V2CallResult {
        let requestedWindowId = v2UUID(params, "window_id")
        var result: V2CallResult = .ok([:])
        v2MainSync {
            let targetWindow: NSWindow?
            if let requestedWindowId {
                guard let window = AppDelegate.shared?.mainWindow(for: requestedWindowId) else {
                    result = .err(
                        code: "not_found",
                        message: "Window not found",
                        data: [
                            "window_id": requestedWindowId.uuidString,
                            "window_ref": v2Ref(kind: .window, uuid: requestedWindowId)
                        ]
                    )
                    return
                }
                targetWindow = window
            } else {
                targetWindow = NSApp.keyWindow ?? NSApp.mainWindow
            }
            NotificationCenter.default.post(name: .commandPaletteRenamePanelRequested, object: targetWindow)
        }
        return result
    }

    private func v2DebugCommandPaletteVisible(params: [String: Any]) -> V2CallResult {
        guard let windowId = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid window_id", data: nil)
        }
        var visible = false
        v2MainSync {
            visible = AppDelegate.shared?.isCommandPaletteVisible(windowId: windowId) ?? false
        }
        return .ok([
            "window_id": windowId.uuidString,
            "window_ref": v2Ref(kind: .window, uuid: windowId),
            "visible": visible
        ])
    }

    private func v2DebugCommandPaletteSelection(params: [String: Any]) -> V2CallResult {
        guard let windowId = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid window_id", data: nil)
        }
        var visible = false
        var selectedIndex = 0
        v2MainSync {
            visible = AppDelegate.shared?.isCommandPaletteVisible(windowId: windowId) ?? false
            selectedIndex = AppDelegate.shared?.commandPaletteSelectionIndex(windowId: windowId) ?? 0
        }
        return .ok([
            "window_id": windowId.uuidString,
            "window_ref": v2Ref(kind: .window, uuid: windowId),
            "visible": visible,
            "selected_index": max(0, selectedIndex)
        ])
    }

    private func v2DebugCommandPaletteResults(params: [String: Any]) -> V2CallResult {
        guard let windowId = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid window_id", data: nil)
        }
        let requestedLimit = params["limit"] as? Int
        let limit = max(1, min(100, requestedLimit ?? 20))

        var visible = false
        var selectedIndex = 0
        var snapshot = CommandPaletteDebugSnapshot.empty

        v2MainSync {
            visible = AppDelegate.shared?.isCommandPaletteVisible(windowId: windowId) ?? false
            selectedIndex = AppDelegate.shared?.commandPaletteSelectionIndex(windowId: windowId) ?? 0
            snapshot = AppDelegate.shared?.commandPaletteSnapshot(windowId: windowId) ?? .empty
        }

        let rows = Array(snapshot.results.prefix(limit)).map { row in
            [
                "command_id": row.commandId,
                "title": row.title,
                "shortcut_hint": v2OrNull(row.shortcutHint),
                "trailing_label": v2OrNull(row.trailingLabel),
                "score": row.score
            ] as [String: Any]
        }

        return .ok([
            "window_id": windowId.uuidString,
            "window_ref": v2Ref(kind: .window, uuid: windowId),
            "visible": visible,
            "selected_index": max(0, selectedIndex),
            "query": snapshot.query,
            "mode": snapshot.mode,
            "results": rows
        ])
    }

    private func v2DebugCommandPaletteRenameInputInteraction(params: [String: Any]) -> V2CallResult {
        let requestedWindowId = v2UUID(params, "window_id")
        var result: V2CallResult = .ok([:])
        v2MainSync {
            let targetWindow: NSWindow?
            if let requestedWindowId {
                guard let window = AppDelegate.shared?.mainWindow(for: requestedWindowId) else {
                    result = .err(
                        code: "not_found",
                        message: "Window not found",
                        data: [
                            "window_id": requestedWindowId.uuidString,
                            "window_ref": v2Ref(kind: .window, uuid: requestedWindowId)
                        ]
                    )
                    return
                }
                targetWindow = window
            } else {
                targetWindow = NSApp.keyWindow ?? NSApp.mainWindow
            }
            NotificationCenter.default.post(name: .commandPaletteRenameInputInteractionRequested, object: targetWindow)
        }
        return result
    }

    private func v2DebugCommandPaletteRenameInputDeleteBackward(params: [String: Any]) -> V2CallResult {
        let requestedWindowId = v2UUID(params, "window_id")
        var result: V2CallResult = .ok([:])
        v2MainSync {
            let targetWindow: NSWindow?
            if let requestedWindowId {
                guard let window = AppDelegate.shared?.mainWindow(for: requestedWindowId) else {
                    result = .err(
                        code: "not_found",
                        message: "Window not found",
                        data: [
                            "window_id": requestedWindowId.uuidString,
                            "window_ref": v2Ref(kind: .window, uuid: requestedWindowId)
                        ]
                    )
                    return
                }
                targetWindow = window
            } else {
                targetWindow = NSApp.keyWindow ?? NSApp.mainWindow
            }
            NotificationCenter.default.post(name: .commandPaletteRenameInputDeleteBackwardRequested, object: targetWindow)
        }
        return result
    }

    private func v2DebugCommandPaletteRenameInputSelection(params: [String: Any]) -> V2CallResult {
        guard let windowId = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid window_id", data: nil)
        }

        var result: V2CallResult = .ok([
            "window_id": windowId.uuidString,
            "window_ref": v2Ref(kind: .window, uuid: windowId),
            "focused": false,
            "selection_location": 0,
            "selection_length": 0,
            "text_length": 0
        ])

        v2MainSync {
            guard let window = AppDelegate.shared?.mainWindow(for: windowId) else {
                result = .err(
                    code: "not_found",
                    message: "Window not found",
                    data: ["window_id": windowId.uuidString, "window_ref": v2Ref(kind: .window, uuid: windowId)]
                )
                return
            }
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else {
                return
            }
            let selectedRange = editor.selectedRange()
            let textLength = (editor.string as NSString).length
            result = .ok([
                "window_id": windowId.uuidString,
                "window_ref": v2Ref(kind: .window, uuid: windowId),
                "focused": true,
                "selection_location": max(0, selectedRange.location),
                "selection_length": max(0, selectedRange.length),
                "text_length": max(0, textLength)
            ])
        }

        return result
    }

    private func v2DebugCommandPaletteRenameInputSelectAll(params: [String: Any]) -> V2CallResult {
        if let rawEnabled = params["enabled"] {
            guard let enabled = rawEnabled as? Bool else {
                return .err(
                    code: "invalid_params",
                    message: "enabled must be a bool",
                    data: ["enabled": rawEnabled]
                )
            }
            v2MainSync {
                UserDefaults.standard.set(
                    enabled,
                    forKey: CommandPaletteRenameSelectionSettings.selectAllOnFocusKey
                )
            }
        }

        var enabled = CommandPaletteRenameSelectionSettings.defaultSelectAllOnFocus
        v2MainSync {
            enabled = CommandPaletteRenameSelectionSettings.selectAllOnFocusEnabled()
        }

        return .ok([
            "enabled": enabled
        ])
    }

    private func v2DebugBrowserAddressBarFocused(params: [String: Any]) -> V2CallResult {
        let requestedSurfaceId = v2UUID(params, "surface_id") ?? v2UUID(params, "panel_id")
        var focusedSurfaceId: UUID?
        v2MainSync {
            focusedSurfaceId = AppDelegate.shared?.focusedBrowserAddressBarPanelId()
        }

        var payload: [String: Any] = [
            "focused_surface_id": v2OrNull(focusedSurfaceId?.uuidString),
            "focused_surface_ref": v2Ref(kind: .surface, uuid: focusedSurfaceId),
            "focused_panel_id": v2OrNull(focusedSurfaceId?.uuidString),
            "focused_panel_ref": v2Ref(kind: .surface, uuid: focusedSurfaceId),
            "focused": focusedSurfaceId != nil
        ]

        if let requestedSurfaceId {
            payload["surface_id"] = requestedSurfaceId.uuidString
            payload["surface_ref"] = v2Ref(kind: .surface, uuid: requestedSurfaceId)
            payload["panel_id"] = requestedSurfaceId.uuidString
            payload["panel_ref"] = v2Ref(kind: .surface, uuid: requestedSurfaceId)
            payload["focused"] = (focusedSurfaceId == requestedSurfaceId)
        }

        return .ok(payload)
    }

    private func v2DebugBrowserFavicon(params: [String: Any]) -> V2CallResult {
        return v2BrowserWithPanel(params: params) { _, ws, surfaceId, browserPanel in
            let pngData = browserPanel.faviconPNGData
            return .ok([
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                "has_favicon": pngData != nil,
                "png_base64": pngData?.base64EncodedString() ?? "",
                "current_url": v2OrNull(browserPanel.currentURL?.absoluteString)
            ])
        }
    }

    private func v2DebugSidebarVisible(params: [String: Any]) -> V2CallResult {
        guard let windowId = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid window_id", data: nil)
        }
        var visibility: Bool?
        v2MainSync {
            visibility = AppDelegate.shared?.sidebarVisibility(windowId: windowId)
        }
        guard let visible = visibility else {
            return .err(
                code: "not_found",
                message: "Window not found",
                data: ["window_id": windowId.uuidString, "window_ref": v2Ref(kind: .window, uuid: windowId)]
            )
        }
        return .ok([
            "window_id": windowId.uuidString,
            "window_ref": v2Ref(kind: .window, uuid: windowId),
            "visible": visible
        ])
    }

    private func v2DebugIsTerminalFocused(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2String(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing panel_id", data: nil)
        }
        let resp = isTerminalFocused(surfaceId)
        if resp.hasPrefix("ERROR") {
            return .err(code: "internal_error", message: resp, data: nil)
        }
        return .ok(["focused": resp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "true"])
    }

    private func v2DebugReadTerminalText(params: [String: Any]) -> V2CallResult {
        let surfaceArg = v2String(params, "surface_id") ?? ""
        let resp = readTerminalText(surfaceArg)
        guard resp.hasPrefix("OK ") else {
            return .err(code: "internal_error", message: resp, data: nil)
        }
        let b64 = String(resp.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        return .ok(["base64": b64])
    }

    private func v2DebugRenderStats(params: [String: Any]) -> V2CallResult {
        let surfaceArg = v2String(params, "surface_id") ?? ""
        let resp = renderStats(surfaceArg)
        guard resp.hasPrefix("OK ") else {
            return .err(code: "internal_error", message: resp, data: nil)
        }
        let jsonStr = String(resp.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = jsonStr.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return .err(code: "internal_error", message: "render_stats JSON decode failed", data: ["payload": String(jsonStr.prefix(200))])
        }
        return .ok(["stats": obj])
    }

    private func v2DebugLayout() -> V2CallResult {
        let resp = layoutDebug()
        guard resp.hasPrefix("OK ") else {
            return .err(code: "internal_error", message: resp, data: nil)
        }
        let jsonStr = String(resp.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = jsonStr.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return .err(code: "internal_error", message: "layout_debug JSON decode failed", data: ["payload": String(jsonStr.prefix(200))])
        }
        return .ok(["layout": obj])
    }

    private func v2DebugPortalStats() -> V2CallResult {
        var payload: [String: Any] = v2MainSync {
            TerminalWindowPortalRegistry.debugPortalStats()
        }
        payload["browser_portal_entries"] = v2MainSync { BrowserWindowPortalRegistry.debugEntryCount() }
        return .ok(payload)
    }

    private func v2DebugBonsplitUnderflowCount() -> V2CallResult {
        let resp = bonsplitUnderflowCount()
        guard resp.hasPrefix("OK ") else { return .err(code: "internal_error", message: resp, data: nil) }
        let n = Int(resp.split(separator: " ").last ?? "0") ?? 0
        return .ok(["count": n])
    }

    private func v2DebugResetBonsplitUnderflowCount() -> V2CallResult {
        let resp = resetBonsplitUnderflowCount()
        return resp == "OK" ? .ok([:]) : .err(code: "internal_error", message: resp, data: nil)
    }

    private func v2DebugEmptyPanelCount() -> V2CallResult {
        let resp = emptyPanelCount()
        guard resp.hasPrefix("OK ") else { return .err(code: "internal_error", message: resp, data: nil) }
        let n = Int(resp.split(separator: " ").last ?? "0") ?? 0
        return .ok(["count": n])
    }

    private func v2DebugResetEmptyPanelCount() -> V2CallResult {
        let resp = resetEmptyPanelCount()
        return resp == "OK" ? .ok([:]) : .err(code: "internal_error", message: resp, data: nil)
    }

    private func v2DebugFocusNotification(params: [String: Any]) -> V2CallResult {
        guard let wsId = v2String(params, "workspace_id") else {
            return .err(code: "invalid_params", message: "Missing workspace_id", data: nil)
        }
        let surfaceId = v2String(params, "surface_id")
        let args = surfaceId != nil ? "\(wsId) \(surfaceId!)" : wsId
        let resp = focusFromNotification(args)
        return resp == "OK" ? .ok([:]) : .err(code: "internal_error", message: resp, data: nil)
    }

#if DEBUG
    /// C11H-349: the operator's own notification open (a banner click), for a
    /// guest proof where macOS banners cannot be clicked. The open runs with no
    /// socket context, exactly as `userNotificationCenter(_:didReceive:)` runs it.
    private func v2DebugOpenNotification(params: [String: Any]) -> V2CallResult {
        guard let workspaceID = v2String(params, "workspace_id").flatMap(UUID.init(uuidString:)) else {
            return .err(code: "invalid_params", message: "Missing workspace_id (a UUID)", data: nil)
        }
        let panelID = v2String(params, "surface_id").flatMap(UUID.init(uuidString:))
        let opened = v2MainSync {
            AppDelegate.shared?.operatorOpenNotification(
                workspaceId: workspaceID, surfaceId: panelID, notificationId: nil) == true
        }
        return .ok(["opened": opened])
    }
#endif

    private func v2DebugFlashCount(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2String(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing panel_id", data: nil)
        }
        let resp = flashCount(surfaceId)
        guard resp.hasPrefix("OK ") else { return .err(code: "internal_error", message: resp, data: nil) }
        let n = Int(resp.split(separator: " ").last ?? "0") ?? 0
        return .ok(["count": n])
    }

    private func v2DebugResetFlashCounts() -> V2CallResult {
        let resp = resetFlashCounts()
        return resp == "OK" ? .ok([:]) : .err(code: "internal_error", message: resp, data: nil)
    }

    private func v2DebugPanelSnapshot(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2String(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing panel_id", data: nil)
        }
        let label = v2String(params, "label") ?? ""
        let args = label.isEmpty ? surfaceId : "\(surfaceId) \(label)"
        let resp = panelSnapshot(args)
        guard resp.hasPrefix("OK ") else { return .err(code: "internal_error", message: resp, data: nil) }
        let payload = String(resp.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = payload.split(separator: " ", maxSplits: 4).map(String.init)
        guard parts.count == 5 else {
            return .err(code: "internal_error", message: "panel_snapshot parse failed", data: ["payload": payload])
        }
        return .ok([
            "surface_id": parts[0],
            "changed_pixels": Int(parts[1]) ?? -1,
            "width": Int(parts[2]) ?? 0,
            "height": Int(parts[3]) ?? 0,
            "path": parts[4]
        ])
    }

    private func v2DebugPanelSnapshotReset(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2String(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing panel_id", data: nil)
        }
        let resp = panelSnapshotReset(surfaceId)
        return resp == "OK" ? .ok([:]) : .err(code: "internal_error", message: resp, data: nil)
    }

    /// The detail the tab sheet would show for a surface, as JSON: agent tag, type,
    /// status, clocks (ISO 8601) and the text clocks (`turn`, `tools`, `tokens`).
    /// Read-only; opens nothing. For validating the sheet's inputs without a screenshot.
    private func v2DebugPanelSheetDetail(params: [String: Any]) -> V2CallResult {
        guard let (workspace, surfaceId) = v2ResolveWorkspaceSurface(params: params) else {
            return .err(code: "not_found", message: "panel not found", data: nil)
        }
        var payload: [String: Any]?
        v2MainSync {
            guard let detail = workspace.panelSheetDetail(panelId: surfaceId) else { return }
            let iso = ISO8601DateFormatter()
            payload = [
                "surface_id": surfaceId.uuidString,
                "title": v2OrNull(detail.title),
                "agent_label": v2OrNull(detail.agentLabel),
                "agent_tint": v2OrNull(detail.agentTintHex),
                "type_label": v2OrNull(detail.typeLabel),
                "subtitle": v2OrNull(detail.subtitle),
                "status": v2OrNull(detail.status?.kind.rawValue),
                "clocks": detail.clocks.mapValues { iso.string(from: $0) },
                "clock_texts": detail.clockTexts,
            ]
        }
        guard let payload else {
            return .err(code: "not_found", message: "no detail for panel", data: nil)
        }
        return .ok(payload)
    }

    /// Test seam: opens (default) or closes the tab sheet of the pane hosting
    /// `surface_id` (or the focused surface), without a click.
    private func v2DebugPanelSheetOpen(params: [String: Any]) -> V2CallResult {
        guard let (workspace, surfaceId) = v2ResolveWorkspaceSurface(params: params) else {
            return .err(code: "not_found", message: "panel not found", data: nil)
        }
        let open = v2Bool(params, "open") ?? true
        var paneFound = false
        v2MainSync {
            guard let paneId = workspace.paneId(forPanelId: surfaceId) else { return }
            paneFound = true
            workspace.bonsplitController.setTabSheetOpen(open, inPane: paneId)
        }
        guard paneFound else {
            return .err(code: "not_found", message: "area not found", data: nil)
        }
        return .ok(["open": open, "surface_id": surfaceId.uuidString])
    }

    private func debugDouble(_ params: [String: Any], _ key: String) -> Double? {
        (params[key] as? Double) ?? (params[key] as? Int).map(Double.init) ?? (params[key] as? NSNumber)?.doubleValue
    }

    /// Test seam: opens (default) or closes the rail of the pane hosting `surface_id`.
    private func v2DebugPanelRailOpen(params: [String: Any]) -> V2CallResult {
        guard let (workspace, surfaceId) = v2ResolveWorkspaceSurface(params: params) else {
            return .err(code: "not_found", message: "panel not found", data: nil)
        }
        let open = v2Bool(params, "open") ?? true
        var found = false
        v2MainSync {
            guard let paneId = workspace.paneId(forPanelId: surfaceId) else { return }
            found = true
            workspace.bonsplitController.setRailOpen(open, inPane: paneId)
        }
        return found ? .ok(["open": open]) : .err(code: "not_found", message: "area not found", data: nil)
    }

    /// Test seam: scrolls the tab strip of the pane hosting `surface_id` to `offset`.
    private func v2DebugPanelStripScroll(params: [String: Any]) -> V2CallResult {
        guard let (workspace, surfaceId) = v2ResolveWorkspaceSurface(params: params) else {
            return .err(code: "not_found", message: "panel not found", data: nil)
        }
        let offset = CGFloat(debugDouble(params, "offset") ?? 0)
        var found = false
        v2MainSync {
            guard let paneId = workspace.paneId(forPanelId: surfaceId) else { return }
            found = true
            workspace.bonsplitController.setTabStripScrollOffset(offset, inPane: paneId)
        }
        return found ? .ok(["offset": Double(offset)]) : .err(code: "not_found", message: "area not found", data: nil)
    }

    /// Test seam: lights the tab of `surface_id` (and its sheet row) as linked
    /// hover would; `clear: true` clears. `from_sheet` picks the origin.
    private func v2DebugPanelSheetHover(params: [String: Any]) -> V2CallResult {
        guard let (workspace, surfaceId) = v2ResolveWorkspaceSurface(params: params) else {
            return .err(code: "not_found", message: "panel not found", data: nil)
        }
        let clear = v2Bool(params, "clear") ?? false
        let fromSheet = v2Bool(params, "from_sheet") ?? true
        v2MainSync {
            if clear {
                workspace.bonsplitController.setLinkedHover(tabId: nil, fromSheet: fromSheet)
            } else if let bonsplitTabId = workspace.bonsplitTabIdFromTabId(surfaceId) {
                workspace.bonsplitController.setLinkedHover(tabId: bonsplitTabId, fromSheet: fromSheet)
            }
        }
        return .ok(["clear": clear, "from_sheet": fromSheet])
    }

    private func v2DebugScreenshot(params: [String: Any]) -> V2CallResult {
        let label = v2String(params, "label") ?? ""
        let resp = captureScreenshot(label)
        guard resp.hasPrefix("OK ") else {
            return .err(code: "internal_error", message: resp, data: nil)
        }
        let payload = String(resp.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = payload.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            return .err(code: "internal_error", message: "screenshot parse failed", data: ["payload": payload])
        }
        return .ok([
            "screenshot_id": parts[0],
            "path": parts[1]
        ])
    }

    /// Test-only: snapshot the resolved workspace and immediately restore the
    /// snapshot onto the same workspace. Phase 1 uses this to assert that panel
    /// UUIDs survive the round-trip without a full app restart.
    ///
    /// Returns `{ "before": [uuid,...], "after": [uuid,...] }` — callers
    /// compare the sets to verify stability.
    private func v2DebugSessionRoundTrip(params: [String: Any]) -> V2CallResult {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        var before: [String] = []
        var after: [String] = []
        var failureMessage: String?
        v2MainSync {
            guard let workspace = self.v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                failureMessage = "workspace_not_found"
                return
            }
            before = workspace.panels.keys.map { $0.uuidString }.sorted()
            let snapshot = workspace.sessionSnapshot(includeScrollback: false)
            workspace.restoreSessionSnapshot(snapshot)
            PanelAttentionService.shared.refreshAllDelegationDepths()
            after = workspace.panels.keys.map { $0.uuidString }.sorted()
        }
        if let failureMessage {
            return .err(code: "workspace_not_found", message: failureMessage, data: nil)
        }
        return .ok([
            "before": before,
            "after": after
        ])
    }

    /// Phase 1.5 workspace-id round-trip: snapshot the entire `TabManager`
    /// (all workspaces in the target window), then restore it in place.
    /// Returns the ordered workspace UUIDs before and after so callers can
    /// assert that workspace IDs survive a save/load cycle.
    private func v2DebugSessionRoundTripWorkspaces(params: [String: Any]) -> V2CallResult {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        var before: [String] = []
        var after: [String] = []
        v2MainSync {
            before = workspaceManager.workspaces.map { $0.id.uuidString }
            let snapshot = workspaceManager.sessionSnapshot(includeScrollback: false)
            workspaceManager.restoreSessionSnapshot(snapshot)
            PanelAttentionService.shared.refreshAllDelegationDepths()
            after = workspaceManager.workspaces.map { $0.id.uuidString }
        }
        return .ok([
            "before": before,
            "after": after
        ])
    }

#endif
}

extension TerminalController {
    /// Low-frequency explicit snapshot: AppKit requires the single main hop.
    /// Only copied values escape it; identity strings, timestamps and JSON encoding run on the worker.
    nonisolated func v2PortalSnapshotWorker(id: Any?, params: [String: Any], timeout: TimeInterval = 8) -> String {
        // Reuse the existing deadline form used by terminal inspection. It
        // cancels unstarted copies and lets the worker return even if a running
        // main operation stalls; it cannot preempt AppKit work already started.
        let operation = SelectionReadOperation<V2CallResult>(timeout: timeout)
        let capture = {
            MainActor.assumeIsolated {
                guard operation.beginCapture() else { return }
                operation.complete(self.v2PortalSnapshotOnMain(params: params))
            }
        }
        if Thread.isMainThread { capture() } else { DispatchQueue.main.async(execute: capture) }
        guard let result = operation.wait() else {
            return v2Error(id: id, code: "main_thread_timeout", message: String(
                localized: "browser.profile.error.mainThreadTimeout", defaultValue: "Main thread did not respond within deadline"
            ))
        }
        guard case .ok(let copied) = result,
              var payload = PortalSnapshotEncoding.json(copied) as? [String: Any] else { return v2Result(id: id, result) }
        if let epoch = payload.removeValue(forKey: "capture_epoch_seconds") as? Double {
            let formatter = ISO8601DateFormatter()
            formatter.timeZone = .current
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            payload["local_time"] = formatter.string(from: Date(timeIntervalSince1970: epoch))
            payload["time_zone"] = TimeZone.current.identifier
        }
        payload["serialization_on_main_thread"] = Thread.isMainThread
        payload["build"] = [
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "number": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        ]
        payload["process_id"] = ProcessInfo.processInfo.processIdentifier
        return v2Ok(id: id, result: payload)
    }

    private func v2PortalSnapshotOnMain(params: [String: Any]) -> V2CallResult {
        let start = DispatchTime.now().uptimeNanoseconds
        if let rejection = v2RejectUnresolvedTargetRefs(params) { return rejection }
        guard let windowId = v2UUID(params, "window_id") else {
            return .err(code: "invalid_params", message: String(localized: "socket.error.window_id", defaultValue: "Missing or invalid window_id"), data: nil)
        }
        guard let window = AppDelegate.shared?.mainWindow(for: windowId),
              let manager = AppDelegate.shared?.workspaceManagerFor(windowId: windowId) else {
            return .err(code: "not_found", message: String(localized: "socket.error.window_not_found", defaultValue: "Window not found"), data: ["window_id": windowId.uuidString])
        }
        // No scriptableMainWindows/context reindex or portal(for:) calls here.
        var identities: [ObjectIdentifier: [String: UUID]] = [:]
        var panelsVisited = 0
        var identityTruncated = false
        outer: for workspace in manager.workspaces.prefix(PortalSnapshotGeometry.entryLimit) {
            for (id, panel) in workspace.panels {
                guard panelsVisited < PortalSnapshotGeometry.entryLimit else { identityTruncated = true; break outer }
                panelsVisited += 1
                let identity = ["workspace_id": workspace.id, "panel_id": id]
                if let terminal = panel as? TerminalPanel { identities[ObjectIdentifier(terminal.surface.hostedView)] = identity }
                if let browser = panel as? BrowserPanel { identities[ObjectIdentifier(browser.webView)] = identity }
            }
        }
        identityTruncated = identityTruncated || manager.workspaces.count > PortalSnapshotGeometry.entryLimit
        let geometry = PortalSnapshotGeometry(window: window)
        var payload: [String: Any] = [
            "schema_version": 1, "geometry_semantics": "current calculated geometry; not last painted",
            "coordinate_units": "points", "window_id": windowId,
            "window_source_id": PortalSnapshotGeometry.token(window),
            "window_frame": PortalSnapshotGeometry.rect(window.frame), "backing_scale": window.backingScaleFactor,
            "selected_workspace_id": manager.selectedWorkspaceId as Any? ?? NSNull(),
            "first_responder_source_id": window.firstResponder.map(PortalSnapshotGeometry.token) as Any? ?? NSNull(),
            "capture_epoch_seconds": Date().timeIntervalSince1970, "monotonic_nanoseconds": start,
            "limits": ["entries_per_portal": PortalSnapshotGeometry.entryLimit, "native_views": PortalSnapshotGeometry.viewLimit,
                       "native_dividers": PortalSnapshotGeometry.dividerLimit, "panel_identities": PortalSnapshotGeometry.entryLimit],
            "panel_identities_visited": panelsVisited, "panel_identities_truncated": identityTruncated,
            "native_geometry": geometry.payload,
            "terminal_portal": TerminalWindowPortalRegistry.diagnosticSnapshot(window: window, geometry: geometry, identities: identities),
            "browser_portal": BrowserWindowPortalRegistry.diagnosticSnapshot(window: window, geometry: geometry, identities: identities)
        ]
        payload["main_copy_duration_ms"] = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        return .ok(payload)
    }
}
