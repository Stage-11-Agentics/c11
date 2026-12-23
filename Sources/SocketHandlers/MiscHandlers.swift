import AppKit
import Carbon.HIToolbox
import CryptoKit
import Foundation
import Darwin
import Bonsplit
import WebKit

// C11-159: per-domain socket handler unit extracted verbatim from
// TerminalController.swift. Mechanical relocation, zero behavior change.
extension TerminalController {
    /// v2 dispatch slice for the `settings.*,sidebar.*,session.*,tab.*,mailbox.*` domain(s).
    /// Byte-identical routing and wire responses to the original processV2Command cases.
    func v2DispatchMisc(_ method: String, id: Any?, params: [String: Any]) -> String {
        switch method {
        case "settings.open":
            return v2Result(id: id, self.v2SettingsOpen(params: params))
        case "settings.shortcuts.list":
            return v2Result(id: id, self.v2SettingsShortcutsList(params: params))
        case "settings.shortcuts.set":
            return v2Result(id: id, self.v2SettingsShortcutsSet(params: params))
        case "settings.shortcuts.reset":
            return v2Result(id: id, self.v2SettingsShortcutsReset(params: params))
        case "panel.action":
            return v2Result(id: id, self.v2RejectUnresolvedTargetRefs(params) ?? self.v2PanelAction(params: params))
        case "session.save":
            return v2Result(id: id, self.v2SessionSave(params: params))
        case "mailbox.resolve":
            return v2Result(id: id, self.v2MailboxResolve(params: params))
        case "messages.view":
            return v2Result(id: id, self.v2MessagesView(params: params))
        case "sidebar.state":
            return v2Result(id: id, self.v2SidebarState(params: params))
        default:
            return v2Error(id: id, code: "method_not_found", message: "Unknown method")
        }
    }

    /// Open or refresh the app-owned messages page. The page writer is always
    /// asynchronous here: a missing page schedules an off-main rebuild and
    /// returns immediately, so a socket request cannot wedge the app behind a
    /// writer-queue sync. This method is deliberately not a focus intent;
    /// opening a monitoring view must preserve the operator's workspace/tab.
    private func v2MessagesView(params: [String: Any]) -> V2CallResult {
        MessagesPageWriter.shared.start()
        guard (try? EventLogLayout.defaultStateURL()) != nil else {
            return .err(code: "unavailable", message: "Messages page path is unavailable", data: nil)
        }
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        let hasExplicitWorkspace = params.keys.contains("workspace_id")
        let creatorPanelId = v2UUID(params, "caller_panel_id")
        let targetWorkspaceID: UUID? = v2MainSync {
            if hasExplicitWorkspace {
                guard let requestedWorkspaceID = v2UUID(params, "workspace_id"),
                      workspaceManager.workspaces.contains(where: { $0.id == requestedWorkspaceID }) else {
                    return nil
                }
                return requestedWorkspaceID
            }
            return (workspaceManager.selectedWorkspace ?? workspaceManager.workspaces.first)?.id
        }
        guard let targetWorkspaceID else {
            let missingWorkspaceData: [String: Any]? = hasExplicitWorkspace
                ? ["workspace_id": v2String(params, "workspace_id") ?? ""]
                : nil
            return .err(
                code: hasExplicitWorkspace ? "not_found" : "unavailable",
                message: hasExplicitWorkspace ? "Workspace not found" : "No workspace available",
                data: missingWorkspaceData
            )
        }

        // Only the page where the writer keeps it, never one at c11's default
        // path unchecked: the browser loads it by path (C11-729).
        guard let pageURL = MessagesPageWriter.shared.keptPage() else {
            MessagesPageWriter.shared.ensurePage { [weak self, weak workspaceManager] result in
                guard case let .success(readyURL) = result,
                      let self,
                      let workspaceManager else { return }
                DispatchQueue.main.async {
                    _ = self.v2OpenMessagesPage(
                        pageURL: readyURL,
                        workspaceManager: workspaceManager,
                        targetWorkspaceID: targetWorkspaceID,
                        creatorPanelId: creatorPanelId
                    )
                }
            }
            return .ok([
                "workspace_id": targetWorkspaceID.uuidString,
                "pending": true,
            ])
        }

        return v2MainSync {
            v2OpenMessagesPage(
                pageURL: pageURL,
                workspaceManager: workspaceManager,
                targetWorkspaceID: targetWorkspaceID,
                creatorPanelId: creatorPanelId
            )
        }
    }

    @MainActor
    private func v2OpenMessagesPage(
        pageURL: URL,
        workspaceManager: WorkspaceManager,
        targetWorkspaceID: UUID,
        creatorPanelId: UUID?
    ) -> V2CallResult {
        guard let targetWorkspace = workspaceManager.workspaces.first(where: { $0.id == targetWorkspaceID }) else {
            return .err(code: "not_found", message: "Workspace not found", data: [
                "workspace_id": targetWorkspaceID.uuidString
            ])
        }

        let browsers = targetWorkspace.panels.values.compactMap { $0 as? BrowserPanel }
        let pagePath = pageURL.standardizedFileURL.path
        if let existingPanel = browsers.first(where: { $0.currentURL?.standardizedFileURL.path == pagePath })
            ?? browsers.first(where: { panel in
                panel.currentURL.map { MessagesPageWriter.shared.pageLoad(for: $0) != .ordinary } == true
            }) {
            // Reload the page in place, but do not select its workspace or tab.
            // A panel on one of the page's earlier places follows it here
            // (C11-729); a hibernated one is left asleep and loads it here
            // when it wakes.
            if existingPanel.lifecycleState != .hibernated {
                if let currentURL = existingPanel.currentURL, currentURL.standardizedFileURL.path != pagePath {
                    _ = existingPanel.navigate(to: MessagesPageLayout.page(pageURL, keepingFragmentOf: currentURL))
                } else {
                    existingPanel.reload()
                }
            }
            return .ok([
                "url": pageURL.absoluteString,
                "workspace_id": targetWorkspace.id.uuidString,
                "panel_id": existingPanel.id.uuidString,
                "reused": true,
            ])
        }

        guard let pane = targetWorkspace.bonsplitController.focusedPaneId
                    ?? targetWorkspace.bonsplitController.allPaneIds.first,
              let panel = PanelLineage.shared.withCreator(creatorPanelId, operation: {
                  targetWorkspace.newBrowserSurface(inPane: pane, url: pageURL, focus: false)
              }) else {
            return .err(code: "unavailable", message: "No area available for messages page", data: nil)
        }
        return .ok([
            "url": pageURL.absoluteString,
            "workspace_id": targetWorkspace.id.uuidString,
            "panel_id": panel.id.uuidString,
            "reused": false,
        ])
    }

    func v2PanelAction(params: [String: Any]) -> V2CallResult {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let action = v2ActionKey(params) else {
            return .err(code: "invalid_params", message: "Missing action", data: nil)
        }

        // C11-165 COR-1: rename (rename-tab) is a surface/tab-scoped write; an
        // empty or absent ref must not rename the operator-focused tab. Here
        // `tab_id` and `surface_id` both pin the target (line 57 resolves both
        // to a surface id). Other tab.action verbs (close_*, pin, duplicate, …)
        // are outside COR-1's enumerated 10 and keep their focused-tab default.
        if action == "rename",
           let reject = v2RejectInvalidSurfaceRef(
               params,
               targetKeys: ["surface_id", "tab_id", "workspace_id"],
               requiredAnyOf: ["surface_id", "tab_id"]
           ) {
            return reject
        }

        let supportedActions = [
            "rename", "clear_name",
            "close_left", "close_right", "close_others",
            "new_terminal_right", "new_browser_right",
            "reload", "duplicate",
            "pin", "unpin", "mark_read", "mark_unread"
        ]

        var result: V2CallResult = .err(code: "invalid_params", message: "Unknown panel action", data: [
            "action": action,
            "supported_actions": supportedActions
        ])

        v2MainSync {
            guard let workspace = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }

            let surfaceId = v2UUID(params, "surface_id") ?? v2UUID(params, "tab_id") ?? workspace.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused panel", data: nil)
                return
            }
            guard workspace.panels[surfaceId] != nil else {
                result = .err(code: "not_found", message: "Panel not found", data: [
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                ])
                return
            }

            let windowId = v2ResolveWindowId(workspaceManager: workspaceManager)

            @MainActor
            func finish(_ extras: [String: Any] = [:]) {
                var payload: [String: Any] = [
                    "action": action,
                    "window_id": v2OrNull(windowId?.uuidString),
                    "window_ref": v2Ref(kind: .window, uuid: windowId),
                    "workspace_id": workspace.id.uuidString,
                    "workspace_ref": v2Ref(kind: .workspace, uuid: workspace.id),
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                ]
                if let paneId = workspace.paneId(forPanelId: surfaceId)?.id {
                    payload["pane_id"] = paneId.uuidString
                    payload["pane_ref"] = v2Ref(kind: .pane, uuid: paneId)
                } else {
                    payload["pane_id"] = NSNull()
                    payload["pane_ref"] = NSNull()
                }
                for (key, value) in extras {
                    payload[key] = value
                }
                result = .ok(payload)
            }

            @MainActor
            func insertionIndexToRight(anchorBonsplitTabId: TabID, inPane paneId: PaneID) -> Int {
                let bonsplitTabs = workspace.bonsplitController.tabs(inPane: paneId)
                guard let anchorIndex = bonsplitTabs.firstIndex(where: { $0.id == anchorBonsplitTabId }) else { return bonsplitTabs.count }
                let pinnedCount = bonsplitTabs.reduce(into: 0) { count, bonsplitTab in
                    if let panelId = workspace.tabIdFromBonsplitTabId(bonsplitTab.id),
                       workspace.isPanelPinned(panelId) {
                        count += 1
                    }
                }
                let rawTarget = min(anchorIndex + 1, bonsplitTabs.count)
                return max(rawTarget, pinnedCount)
            }

            @MainActor
            func heldRefusal(_ bonsplitTabIds: [TabID]) -> V2CallResult? {
                // A pinned panel is passed over, not closed.
                Self.heldPageRefusal(closing: bonsplitTabIds.compactMap(workspace.tabIdFromBonsplitTabId)
                    .filter { !workspace.isPanelPinned($0) })
            }

            @MainActor
            func closePanels(_ bonsplitTabIds: [TabID]) -> (closed: Int, skippedPinned: Int) {
                var closed = 0
                var skippedPinned = 0
                for bonsplitTabId in bonsplitTabIds {
                    guard let panelId = workspace.tabIdFromBonsplitTabId(bonsplitTabId) else { continue }
                    if workspace.isPanelPinned(panelId) {
                        skippedPinned += 1
                        continue
                    }
                    if workspace.panels.count <= 1 {
                        break
                    }
                    if workspace.closePanel(panelId, force: true) {
                        closed += 1
                    }
                }
                return (closed, skippedPinned)
            }

            switch action {
            case "rename":
                guard let titleRaw = v2String(params, "title"),
                      !titleRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    result = .err(code: "invalid_params", message: "Missing or invalid title", data: nil)
                    return
                }
                let title = titleRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                workspace.setPanelCustomTitle(panelId: surfaceId, title: title)
                finish(["title": title])

            case "clear_name":
                workspace.setPanelCustomTitle(panelId: surfaceId, title: nil)
                finish()

            case "pin":
                workspace.setPanelPinned(panelId: surfaceId, pinned: true)
                finish(["pinned": true])

            case "unpin":
                workspace.setPanelPinned(panelId: surfaceId, pinned: false)
                finish(["pinned": false])

            case "mark_read":
                workspace.markPanelRead(surfaceId)
                finish()

            case "mark_unread", "mark_as_unread":
                workspace.markPanelUnread(surfaceId)
                finish()

            case "reload", "reload_panel", "reload_tab":
                guard let browserPanel = workspace.browserPanel(for: surfaceId) else {
                    result = .err(code: "invalid_state", message: "Reload is only available for browser panels", data: nil)
                    return
                }
                if browserPanel.operatorOnly != nil {
                    result = Self.operatorOnlyRefusal(surfaceId)
                    return
                }
                browserPanel.reload()
                finish()

            case "duplicate", "duplicate_panel", "duplicate_tab":
                guard let anchorBonsplitTabId = workspace.bonsplitTabIdFromTabId(surfaceId),
                      let paneId = workspace.paneId(forPanelId: surfaceId),
                      let browserPanel = workspace.browserPanel(for: surfaceId) else {
                    result = .err(code: "invalid_state", message: "Duplicate is only available for browser panels", data: nil)
                    return
                }
                if browserPanel.operatorOnly != nil {
                    result = Self.operatorOnlyRefusal(surfaceId)
                    return
                }
                // C11H-353: a `c11 show` viewer is never copied into an ordinary panel.
                guard browserPanel.showViewer == nil else {
                    result = .err(code: ShowSpec.Code.displayOnly, message: "A show viewer is display only and cannot be duplicated", data: nil)
                    return
                }

                let targetIndex = insertionIndexToRight(anchorBonsplitTabId: anchorBonsplitTabId, inPane: paneId)
                guard let newPanel = PanelLineage.shared.withCreator(v2UUID(params, "caller_panel_id"), operation: {
                    workspace.newBrowserSurface(
                        inPane: paneId,
                        url: browserPanel.currentURL,
                        focus: true
                    )
                }) else {
                    result = .err(code: "internal_error", message: "Failed to duplicate panel", data: nil)
                    return
                }
                _ = workspace.reorderSurface(panelId: newPanel.id, toIndex: targetIndex)
                finish([
                    "created_surface_id": newPanel.id.uuidString,
                    "created_surface_ref": v2Ref(kind: .surface, uuid: newPanel.id),
                ])

            case "new_terminal_right", "new_terminal_to_right", "new_terminal_panel_to_right", "new_terminal_tab_to_right":
                guard let anchorBonsplitTabId = workspace.bonsplitTabIdFromTabId(surfaceId),
                      let paneId = workspace.paneId(forPanelId: surfaceId) else {
                    result = .err(code: "not_found", message: "Area for panel not found", data: nil)
                    return
                }

                let targetIndex = insertionIndexToRight(anchorBonsplitTabId: anchorBonsplitTabId, inPane: paneId)
                guard let newPanel = PanelLineage.shared.withCreator(v2UUID(params, "caller_panel_id"), operation: {
                    workspace.newTerminalSurface(inPane: paneId, focus: true)
                }) else {
                    result = .err(code: "internal_error", message: "Failed to create panel", data: nil)
                    return
                }
                _ = workspace.reorderSurface(panelId: newPanel.id, toIndex: targetIndex)
                finish([
                    "created_surface_id": newPanel.id.uuidString,
                    "created_surface_ref": v2Ref(kind: .surface, uuid: newPanel.id),
                ])

            case "new_browser_right", "new_browser_to_right", "new_browser_panel_to_right", "new_browser_tab_to_right":
                guard let anchorBonsplitTabId = workspace.bonsplitTabIdFromTabId(surfaceId),
                      let paneId = workspace.paneId(forPanelId: surfaceId) else {
                    result = .err(code: "not_found", message: "Area for panel not found", data: nil)
                    return
                }

                let urlRaw = v2String(params, "url")
                let url = urlRaw.flatMap { URL(string: $0) }
                if urlRaw != nil && url == nil {
                    result = .err(code: "invalid_params", message: "Invalid URL", data: ["url": v2OrNull(urlRaw)])
                    return
                }

                let targetIndex = insertionIndexToRight(anchorBonsplitTabId: anchorBonsplitTabId, inPane: paneId)
                guard let newPanel = PanelLineage.shared.withCreator(v2UUID(params, "caller_panel_id"), operation: {
                    workspace.newBrowserSurface(inPane: paneId, url: url, focus: true)
                }) else {
                    result = .err(code: "internal_error", message: "Failed to create panel", data: nil)
                    return
                }
                _ = workspace.reorderSurface(panelId: newPanel.id, toIndex: targetIndex)
                finish([
                    "created_surface_id": newPanel.id.uuidString,
                    "created_surface_ref": v2Ref(kind: .surface, uuid: newPanel.id),
                ])

            case "close_left", "close_to_left":
                guard let anchorBonsplitTabId = workspace.bonsplitTabIdFromTabId(surfaceId),
                      let paneId = workspace.paneId(forPanelId: surfaceId) else {
                    result = .err(code: "not_found", message: "Area for panel not found", data: nil)
                    return
                }
                let bonsplitTabs = workspace.bonsplitController.tabs(inPane: paneId)
                guard let index = bonsplitTabs.firstIndex(where: { $0.id == anchorBonsplitTabId }) else {
                    result = .err(code: "not_found", message: "Panel not found in area", data: nil)
                    return
                }
                let targetIds = Array(bonsplitTabs.prefix(index).map(\.id))
                if let refusal = heldRefusal(targetIds) { result = refusal; return }
                let closeResult = closePanels(targetIds)
                finish(["closed": closeResult.closed, "skipped_pinned": closeResult.skippedPinned])

            case "close_right", "close_to_right":
                guard let anchorBonsplitTabId = workspace.bonsplitTabIdFromTabId(surfaceId),
                      let paneId = workspace.paneId(forPanelId: surfaceId) else {
                    result = .err(code: "not_found", message: "Area for panel not found", data: nil)
                    return
                }
                let bonsplitTabs = workspace.bonsplitController.tabs(inPane: paneId)
                guard let index = bonsplitTabs.firstIndex(where: { $0.id == anchorBonsplitTabId }) else {
                    result = .err(code: "not_found", message: "Panel not found in area", data: nil)
                    return
                }
                let targetIds = (index + 1 < bonsplitTabs.count) ? Array(bonsplitTabs.suffix(from: index + 1).map(\.id)) : []
                if let refusal = heldRefusal(targetIds) { result = refusal; return }
                let closeResult = closePanels(targetIds)
                finish(["closed": closeResult.closed, "skipped_pinned": closeResult.skippedPinned])

            case "close_others", "close_other_panels", "close_other_tabs":
                guard let anchorBonsplitTabId = workspace.bonsplitTabIdFromTabId(surfaceId),
                      let paneId = workspace.paneId(forPanelId: surfaceId) else {
                    result = .err(code: "not_found", message: "Area for panel not found", data: nil)
                    return
                }
                let targetIds = workspace.bonsplitController.tabs(inPane: paneId)
                    .map(\.id)
                    .filter { $0 != anchorBonsplitTabId }
                if let refusal = heldRefusal(targetIds) { result = refusal; return }
                let closeResult = closePanels(targetIds)
                finish(["closed": closeResult.closed, "skipped_pinned": closeResult.skippedPinned])

            default:
                result = .err(code: "invalid_params", message: "Unknown panel action", data: [
                    "action": action,
                    "supported_actions": supportedActions
                ])
            }
        }

        return result
    }

    /// C11-131 `session.save` — production cousin of the DEBUG-only
    /// `debug.session.save_and_load`. Forces a synchronous full-app session
    /// snapshot while the app keeps running and returns the path + counts.
    ///
    /// Main-actor handling (`v2MainSync`) is intentional and permitted by the
    /// socket threading policy: this is an operator-grade, low-frequency verb
    /// that must build the snapshot from live AppKit/window state and read it
    /// back — it is not a telemetry hot path.
    private func v2SessionSave(params: [String: Any]) -> V2CallResult {
        let includeScrollback = (params["include_scrollback"] as? Bool) ?? false
        let outPath = (params["out"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var result: AppDelegate.SessionSaveResult?
        v2MainSync {
            guard let app = AppDelegate.shared else { return }
            result = app.forceSessionSave(
                includeScrollback: includeScrollback,
                outPath: (outPath?.isEmpty == false) ? outPath : nil
            )
        }
        guard let result else {
            return .err(code: "session_save_failed",
                        message: "forceSessionSave returned nil (no windows or write failed)",
                        data: nil)
        }
        var payload: [String: Any] = [
            "snapshot_path": result.snapshotPath,
            "windows": result.windows,
            "workspaces": result.workspaces,
            "terminal_panels": result.terminalPanels,
            "refs": result.refs
        ]
        if let out = result.outPath { payload["out_path"] = out }
        if let outError = result.outError { payload["out_error"] = outError }
        return .ok(payload)
    }

    /// Resolves a mailbox recipient name to the workspace its envelope should
    /// be delivered into, scanning every live surface across all windows.
    /// Backs `c11 mailbox send`, which routes the envelope into the resolved
    /// workspace's outbox so that workspace's own dispatcher delivers it.
    ///
    /// Params:
    ///   * `to` (string, required) — recipient surface name.
    ///   * `sender_workspace_id` (uuid, required) — the sender's workspace, so
    ///     a local match takes precedence over same-named surfaces elsewhere.
    ///   * `workspace` (string, optional) — disambiguates a name that lives in
    ///     more than one workspace; a workspace UUID or a `workspace:*` ref.
    ///
    /// Returns `{ resolution: "unique"|"ambiguous"|"unresolved",
    /// target_workspace_id?, target_workspace_ref?, surface_ids?, candidates }`.
    private func v2MailboxResolve(params: [String: Any]) -> V2CallResult {
        if params["to_captain"] as? Bool == true { return v2MailboxResolveCaptain(params: params) }

        guard let to = v2String(params, "to"), !to.isEmpty else {
            return .err(code: "invalid_to", message: "to is required", data: nil)
        }
        guard let senderWorkspaceId = v2UUID(params, "sender_workspace_id") else {
            return .err(code: "invalid_sender_workspace_id", message: "sender_workspace_id must be a UUID", data: nil)
        }
        let qualifierStr = v2String(params, "workspace")

        return v2MainSync {
            let surfaces = AppDelegate.shared?.mailboxAddressableSurfaces() ?? []

            // Translate the optional workspace qualifier (UUID or ref string)
            // into a concrete workspace UUID. A raw UUID is honored even when
            // that workspace currently has no addressable surface (it then
            // resolves to `unresolved`, the honest answer). Otherwise match the
            // qualifier against the ref strings of the live workspaces.
            var qualifierUUID: UUID?
            if let qualifierStr, !qualifierStr.isEmpty {
                if let direct = UUID(uuidString: qualifierStr) {
                    qualifierUUID = direct
                } else {
                    let workspaceIds = Set(surfaces.map(\.workspaceId))
                    qualifierUUID = workspaceIds.first { wsId in
                        if let ref = v2Ref(kind: .workspace, uuid: wsId) as? String {
                            return ref == qualifierStr
                        }
                        return false
                    }
                    if qualifierUUID == nil {
                        // Unknown workspace ref → nothing can match it.
                        return .ok([
                            "resolution": "unresolved",
                            "candidates": self.mailboxCandidatePayload(
                                MailboxMatcher.select(
                                    MailboxAddress.parse(to),
                                    from: surfaces,
                                    identity: { $0.identity }
                                )
                            )
                        ])
                    }
                }
            }

            let resolver = MailboxGlobalResolver(surfaces: { surfaces })
            let resolution = resolver.resolve(
                name: to,
                senderWorkspaceId: senderWorkspaceId,
                workspaceQualifier: qualifierUUID
            )

            let candidates = self.mailboxCandidatePayload(
                MailboxMatcher.select(
                    MailboxAddress.parse(to),
                    from: surfaces,
                    identity: { $0.identity }
                )
            )
            switch resolution {
            case .unique(let workspaceId, let surfaceIds):
                let recipients = surfaceIds.map {
                    self.mailboxRecipientPayload(panelID: $0, surfaces: surfaces,
                                                 expectedSession: v2String(params, "opencode_session_id"))
                }
                return .ok([
                    "resolution": "unique",
                    "requested_recipient": to,
                    "recipients": recipients,
                    "target_workspace_id": workspaceId.uuidString,
                    "target_workspace_ref": v2Ref(kind: .workspace, uuid: workspaceId),
                    "surface_ids": surfaceIds.map(\.uuidString),
                    "candidates": candidates
                ])
            case .ambiguous:
                return .ok([
                    "resolution": "ambiguous",
                    "candidates": candidates
                ])
            case .unresolved:
                return .ok([
                    "resolution": "unresolved",
                    "candidates": candidates
                ])
            }
        }
    }

    /// Whether the process behind this request runs in `panel`'s own terminal, by the connection's evidence and
    /// never by what the request says. On main.
    func callerIsVerified(in panel: UUID, of workspace: Workspace) -> Bool {
        guard let context = SocketCommandContext.current else { return false }
        if context.relayMachine != nil {
            // Only the authenticated relay executor sets this context field;
            // its policy replaces every caller alias with the verified panel.
            return context.callerPanelId == panel
        }
        if let key = HCProcessAdmission.shared.panelIdentity(panel)?.key ?? context.hcInventory?.panelBindings[panel] {
            return MailboxCaptainCaller.verify(
                panel: panel, key: key, peerPID: context.callerPID,
                inventory: context.hcInventory, admitted: context.verifiedHCTerminal
            )
        }
        guard let device = context.callerTTYDevice, let tty = workspace.panelTTYNames[panel],
              let panelDevice = TerminalPIDResolver.ttyDevice(for: tty) else { return false }
        return UInt32(bitPattern: panelDevice) == device
    }

    /// Exact captain routing needs current topology. Unlike normal name mail,
    /// it never chooses a local-first match or accepts an environment workspace.
    private func v2MailboxResolveCaptain(params: [String: Any]) -> V2CallResult {
        guard params["to"] == nil, params["workspace"] == nil, params["workspace_id"] == nil,
              params["sender_workspace_id"] == nil,
              let context = SocketCommandContext.current,
              let claimed = context.callerPanelId,
              let app = AppDelegate.shared,
              let located = app.workspaceContainingPanel(panelId: claimed) else {
            return .err(code: "captain_caller_unverified", message: String(localized: "mailbox.captain.callerUnverified",
                defaultValue: "Captain routing requires a verified live calling panel; no envelope was written."), data: nil)
        }
        let callerWorkspace = located.workspace
        guard callerIsVerified(in: claimed, of: callerWorkspace) else {
            return .err(code: "captain_caller_unverified", message: String(localized: "mailbox.captain.callerUnverified",
                defaultValue: "Captain routing requires a verified live calling panel; no envelope was written."), data: nil)
        }
        // Capture now, never the coalesced presentation cache. Includes every
        // window and raw mailbox.address, without title/role interpretation.
        // The caller's workspace resolves its own captain first, then its group's.
        let summary = WorkspaceCaptainCoordinator.captureCurrent().summary(for: callerWorkspace.id)
        switch WorkspaceCaptainMailRoute.route(summary, workspaceGroupID: callerWorkspace.groupId) {
        case .failure(let code, let message, let data):
            return .err(code: code, message: message, data: data)
        case .holder(let address, let holder, let scope):
            let surfaces = app.mailboxAddressableSurfaces()
            let sender = PanelMetadataStore.shared.getMetadata(workspaceId: callerWorkspace.id, surfaceId: claimed).metadata
            var payload: [String: Any] = [
                "resolution": "unique", "captain": address,
                "requested_recipient": "panel:" + address,
                "caller_panel_id": claimed.uuidString,
                "sender_workspace_id": callerWorkspace.id.uuidString,
                "sender_title": sender[MetadataKey.title] as? String ?? "",
                "sender_mailbox_address": sender[MetadataKey.mailboxAddress] ?? NSNull(),
                "target_workspace_id": holder.workspaceID.uuidString,
                "target_workspace_ref": v2Ref(kind: .workspace, uuid: holder.workspaceID),
                "panel_ids": [holder.panelID.uuidString],
                "recipients": [mailboxRecipientPayload(panelID: holder.panelID, surfaces: surfaces, expectedSession: nil)]
            ]
            payload.merge(scope) { current, _ in current }
            return .ok(payload)
        }
    }

    /// Called on main: capability checks inspect the current native route and
    /// panel kind; the identity itself comes only from authenticated capture.
    private func mailboxRecipientPayload(panelID: UUID, surfaces: [MailboxGlobalResolver.PanelRecord],
                                         expectedSession: String?) -> [String: Any] {
        var payload = MailboxPanelResolver.recipientPayload(
            panelID: panelID, surfaces: surfaces,
            sharedOwner: ConversationStorePanelRefCache.shared.mailboxOwner(surfaceId: panelID),
            expectedSession: expectedSession
        ) { ownerID in
            let workspace = AppDelegate.shared?.workspaceContainingPanel(panelId: ownerID)?.workspace
            return workspace?.mailboxDoorbellUnavailableReason(surfaceId: ownerID)
                ?? (workspace == nil ? "target_gone" : nil)
        }
        // C11H-371: a relayed caller learns no other panel's session, nor
        // the panels that share it.
        if let scope = SocketCommandContext.current?.relayReadScope,
           payload["panel_id"] as? String != scope.panel.uuidString {
            payload.removeValue(forKey: "session_id")
            payload.removeValue(forKey: "shared_inboxes")
        }
        return payload
    }

    private func v2SettingsOpen(params: [String: Any]) -> V2CallResult {
        let targetRaw = v2String(params, "target")

        let navigationTarget: SettingsNavigationTarget?
        switch targetRaw {
        case nil:
            navigationTarget = nil
        case SettingsNavigationTarget.keyboardShortcuts.rawValue:
            navigationTarget = .keyboardShortcuts
        case SettingsNavigationTarget.machines.rawValue:
            // c11h: the Herder Topography page.
            navigationTarget = .machines
        default:
            return .err(code: "invalid_params", message: "Unknown settings target", data: ["target": targetRaw ?? ""])
        }

        // C11-724: a socket request opens Settings without activating c11 or
        // taking the key window. `activate` is accepted and ignored, as
        // `focus` is on every verb that is not a window-focus intent.
        DispatchQueue.main.async {
            SocketWindowPresenter.showSettings(navigationTarget)
        }
        return .ok([
            "opened": true,
            "target": navigationTarget?.rawValue ?? "general",
        ])
    }

    private func v2ShortcutPayload(_ action: KeyboardShortcutSettings.Action) -> [String: Any] {
        let current = KeyboardShortcutSettings.shortcut(for: action)
        let fallback = action.defaultShortcut
        return [
            "action": action.scriptName,
            "label": action.label,
            "shortcut": current.comboString,
            "display": current.displayString,
            "default_shortcut": fallback.comboString,
            "default_display": fallback.displayString,
            "customized": current != fallback,
        ]
    }

    private func v2ResolveShortcutAction(_ params: [String: Any]) -> Result<KeyboardShortcutSettings.Action, V2CallResult> {
        let raw = v2String(params, "action") ?? ""
        guard let action = KeyboardShortcutSettings.Action.resolve(scriptName: raw) else {
            return .failure(.err(
                code: raw.isEmpty ? "invalid_params" : "not_found",
                message: raw.isEmpty ? "Missing action" : "Unknown shortcut action",
                data: [
                    "action": raw,
                    "actions": KeyboardShortcutSettings.Action.allCases.map(\.scriptName),
                ]
            ))
        }
        return .success(action)
    }

    /// Other actions bound to the same combo as `action`; only one of them fires.
    private func v2ShortcutConflicts(_ action: KeyboardShortcutSettings.Action) -> [String] {
        let shortcut = KeyboardShortcutSettings.shortcut(for: action)
        guard shortcut != .unbound else { return [] }
        return KeyboardShortcutSettings.Action.allCases
            .filter { $0 != action && KeyboardShortcutSettings.shortcut(for: $0) == shortcut }
            .map(\.scriptName)
    }

    private func v2SettingsShortcutsList(params: [String: Any]) -> V2CallResult {
        let customizedOnly = v2Bool(params, "customized") == true
        let rows = KeyboardShortcutSettings.Action.allCases.map(v2ShortcutPayload)
            .filter { !customizedOnly || ($0["customized"] as? Bool ?? false) }
        return .ok(["shortcuts": rows])
    }

    /// Rebinds one action through the same path as the Settings recorder, so the
    /// menu, key handling, tooltips and an open Settings window update at once.
    private func v2SettingsShortcutsSet(params: [String: Any]) -> V2CallResult {
        let action: KeyboardShortcutSettings.Action
        switch v2ResolveShortcutAction(params) {
        case .success(let resolved): action = resolved
        case .failure(let error): return error
        }
        let comboRaw = (v2String(params, "shortcut") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let shortcut: StoredShortcut
        if comboRaw.lowercased() == "none" {
            shortcut = .unbound
        } else if let parsed = StoredShortcut(combo: comboRaw) {
            shortcut = parsed
        } else {
            return .err(
                code: "invalid_params",
                message: "Invalid shortcut; use modifiers and one key, e.g. ctrl+opt+cmd+x, or none",
                data: ["shortcut": comboRaw]
            )
        }
        if let refusal = shortcut.scriptingRefusal {
            return .err(code: "invalid_params", message: refusal, data: ["shortcut": comboRaw])
        }
        // Same rule as the Settings recorder: Cmd+[ / Cmd+] stay browser navigation.
        if action == .focusHistoryBack || action == .focusHistoryForward,
           shortcut.key == "[" || shortcut.key == "]",
           shortcut.command, !shortcut.shift, !shortcut.option, !shortcut.control {
            return .err(
                code: "invalid_params",
                message: "Cmd+[ and Cmd+] are reserved for browser Back/Forward",
                data: ["shortcut": comboRaw]
            )
        }
        let previous = KeyboardShortcutSettings.shortcut(for: action)
        // Main thread: the change notification drives SwiftUI menu and Settings state.
        // This is an operator configuration write, never telemetry.
        v2MainSync { KeyboardShortcutSettings.setShortcut(shortcut, for: action) }
        var payload = v2ShortcutPayload(action)
        payload["previous"] = previous.comboString
        payload["conflicts"] = v2ShortcutConflicts(action)
        return .ok(payload)
    }

    private func v2SettingsShortcutsReset(params: [String: Any]) -> V2CallResult {
        let actions: [KeyboardShortcutSettings.Action]
        if v2Bool(params, "all") == true {
            actions = KeyboardShortcutSettings.Action.allCases
        } else {
            switch v2ResolveShortcutAction(params) {
            case .success(let resolved): actions = [resolved]
            case .failure(let error): return error
            }
        }
        // Main thread for the same reason as settings.shortcuts.set.
        v2MainSync {
            if actions.count == KeyboardShortcutSettings.Action.allCases.count {
                KeyboardShortcutSettings.resetAll()
            } else {
                actions.forEach { KeyboardShortcutSettings.resetShortcut(for: $0) }
            }
        }
        return .ok(["shortcuts": actions.map { action -> [String: Any] in
            var payload = v2ShortcutPayload(action)
            payload["conflicts"] = v2ShortcutConflicts(action)
            return payload
        }])
    }

    /// Structured `sidebar_state` — JSON variant that includes the M3 `agent_chip` block.
    private func v2SidebarState(params: [String: Any]) -> V2CallResult {
        guard v2UUID(params, "workspace_id") != nil
                || v2UUID(params, "surface_id") != nil
                || v2UUID(params, "tab_id") != nil else {
            return .err(
                code: "missing_ref",
                message: String(localized: "socket.sidebar.state.targetRequired", defaultValue: "sidebar.state requires a workspace or panel target; selected-workspace fallback is disabled"),
                data: nil
            )
        }
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        var payload: [String: Any]?
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else { return }
            let statusEntries = ws.sidebarStatusEntriesInDisplayOrder()
            let metadataBlocks = ws.sidebarMetadataBlocksInDisplayOrder()

            var out: [String: Any] = [
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "status_count": statusEntries.count,
                "meta_block_count": metadataBlocks.count,
                "log_count": ws.logEntries.count
            ]
            if let focused = ws.focusedPanelId {
                out["focused_surface_id"] = focused.uuidString
                out["focused_surface_ref"] = v2Ref(kind: .surface, uuid: focused)
            }

            // Agent chip resolution.
            let chipDict: [String: Any] = self.resolveAgentChipDict(workspace: ws)
            out["agent_chip"] = chipDict
            // C11H-278: each panel's description and when it was last edited.
            let now = Date()
            out["descriptions"] = ws.sidebarDescriptionEntries().map { entry -> [String: Any] in
                var item: [String: Any] = [
                    "panel_id": entry.panelId.uuidString,
                    "panel_ref": v2Ref(kind: .surface, uuid: entry.panelId),
                    "description": entry.description,
                ]
                item.merge(Workspace.descriptionAgeFields(updatedAt: entry.updatedAt, now: now)) { _, new in new }
                return item
            }
            // Exact snapshot includes AppKit window geometry and is read-only.
            out["layout"] = AppDelegate.shared?.sidebarLayout(for: workspaceManager)

            payload = out
        }
        guard let out = payload else {
            return .err(code: "not_found", message: "Workspace not found", data: nil)
        }
        return .ok(out)
    }
}

/// Bind an HC socket peer to the claimed panel's exact terminal. Admission
/// proves membership of this app; captain routing additionally proves which
/// panel, using current kernel identities and the admitted inventory revision.
enum MailboxCaptainCaller {
    static func verify(panel: UUID, key: HCTerminalKey, peerPID: Int32?, inventory: HCInventorySnapshot?,
                       admitted: HCVerifiedTerminal?, uid: UInt32 = getuid(), process: (Int32) -> HCLocalProcess? = HCLocalProcess.read) -> Bool {
        guard let admitted, admitted.key == key, admitted.peerIdentity.pid == peerPID,
              let inventory, inventory.isReady(for: key),
              inventory.panelBindings[panel] == key,
              (inventory.isMerged ? inventory.shardCoreIDs.values.contains(key.owningCoreID)
                : inventory.buildIdentity?.coreID == key.owningCoreID),
              let record = inventory.records[key], record.state == .running,
              record.machineAvailability == .local, let rootPID = record.pid,
              rootPID == admitted.rootIdentity.pid,
              let peerPID, let peer = process(peerPID)?.identity,
              peer == admitted.peerIdentity else { return false }
        var current = peer.pid
        var childStart = peer.startTimeMicroseconds
        for _ in 0..<128 {
            guard let facts = process(current), facts.identity.startTimeMicroseconds <= childStart else { return false }
            if current == rootPID {
                guard facts.admitsAsTerminalRoot(uid: uid), facts.identity == admitted.rootIdentity,
                      record.localProcessIdentity == nil || record.localProcessIdentity == facts.identity,
                      process(peer.pid)?.identity == peer,
                      process(rootPID)?.identity == facts.identity else { return false }
                return true
            }
            guard facts.uid == uid, facts.parentPID > 1, facts.parentPID != current else { return false }
            childStart = facts.identity.startTimeMicroseconds
            current = facts.parentPID
        }
        return false
    }
}
