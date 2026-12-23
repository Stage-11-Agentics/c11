import AppKit
import Carbon.HIToolbox
import CryptoKit
import Foundation
import Bonsplit
import WebKit

private final class HCSocketSendResult: @unchecked Sendable {
    private let lock = NSLock()
    private var value: HCInputOutcome?
    private var status = "checked"
    private var detail: String?
    private var expectation: SendSubmitConfirmation.Expectation?
    private var baseline: SendSubmitConfirmation.Facts?
    private var harness: String?
    private var agentOwned = false
    func setRefusalDetail(_ value: String) { lock.lock(); detail = value; lock.unlock() }
    var refusalDetail: String? { lock.lock(); defer { lock.unlock() }; return detail }
    /// C11-724: why the composer check of a terminal with no screen refused the send.
    private var composer: String?
    func setComposerRefusal(_ value: String) { lock.lock(); composer = value; lock.unlock() }
    var composerRefusal: String? { lock.lock(); defer { lock.unlock() }; return composer }
    /// A mail doorbell's line is out in this panel and unsettled (`MailboxDoorbellRing.isOpen`): the send is
    /// refused as busy, not as a draft.
    private var doorbellOpen = false
    func setDoorbellOpen() { lock.lock(); doorbellOpen = true; lock.unlock() }
    var refusedForDoorbell: Bool { lock.lock(); defer { lock.unlock() }; return doorbellOpen }
    /// Reads that found no dsh prompt and are to be made again (`SendInputGuard.missingPrompt`).
    private var lookCount = 0
    var looks: Int { lock.lock(); defer { lock.unlock() }; return lookCount }
    func noteLook() { lock.lock(); lookCount += 1; lock.unlock() }
    /// C11-724: true while the send is still reading and has asked for no write. A send that runs out of time
    /// in that state wrote nothing, and says so.
    private var reading = false
    func setOnlyReading(_ value: Bool) { lock.lock(); reading = value; lock.unlock() }
    /// The outcome and guard status as they stand, in one step. A send still only reading has refused
    /// nothing yet and written nothing: it reads as busy.
    func readSettled() -> (HCInputOutcome?, String) {
        lock.lock(); defer { lock.unlock() }
        return (value ?? (reading ? .refused(.queueFull) : nil), status)
    }
    func set(_ outcome: HCInputOutcome) { lock.lock(); value = outcome; lock.unlock() }
    func setGuardStatus(_ value: String) { lock.lock(); status = value; lock.unlock() }
    func read() -> (HCInputOutcome?, String) { lock.lock(); defer { lock.unlock() }; return (value, status) }
    /// C11H-298: what the target looked like just before the text was typed, and what its Return must cause.
    func setConfirmation(_ expectation: SendSubmitConfirmation.Expectation, baseline: SendSubmitConfirmation.Facts,
                         harness: String?, agentOwned: Bool) {
        lock.lock()
        self.expectation = expectation; self.baseline = baseline; self.harness = harness; self.agentOwned = agentOwned
        lock.unlock()
    }
    /// An agent owns the terminal: its `submitted` is only ever the agent's confirmed take.
    var targetIsAgent: Bool { lock.lock(); defer { lock.unlock() }; return agentOwned }
    func readConfirmation() -> (SendSubmitConfirmation.Expectation?, SendSubmitConfirmation.Facts?, String?) {
        lock.lock(); defer { lock.unlock() }; return (expectation, baseline, harness)
    }
}

/// How long a send to an hc panel waits for its outcome before it cancels the write.
private let hcSendDeadlineSeconds: TimeInterval = 5

private enum TerminalSelectionCapture {
    case success(bytes: Data, originalCount: Int, hasSelection: Bool, routing: [String: Any])
    case failure(TerminalController.V2CallResult)
}

// C11-159: per-domain socket handler unit extracted verbatim from
// TerminalController.swift. Mechanical relocation, zero behavior change.
extension TerminalController {
    private static let seenTimestampFormatter = ISO8601DateFormatter()

    /// C11-229: `cwd`, `branch`, `worktree` on a surface item (null when
    /// unknown). Main-actor dictionary reads of the values the sidebar chips
    /// render; no probe runs here. Remote workspaces report null.
    func v2SetLocationFields(_ item: inout [String: Any], workspace: Workspace, panel: any Panel) {
        let location = panel.panelType == .terminal
            ? PanelGitLocation.project(
                context: workspace.panelGitContexts[panel.id] ?? nil,
                cwd: workspace.panelDirectories[panel.id],
                isRemote: workspace.isRemoteWorkspace
            )
            : .unknown
        item["cwd"] = v2OrNull(location.cwd)
        item["branch"] = v2OrNull(location.branch)
        item["worktree"] = v2OrNull(location.worktree)
        if panel.panelType == .terminal, let foreground = workspace.hcRemoteForeground[panel.id] {
            // hc's remote facts only: never interpret its PID on this machine.
            item["foreground"] = [
                "name": v2OrNull(foreground.name),
                "pid": v2OrNull(foreground.pid),
            ]
        }
    }

    /// C11-243: set `last_seen_at` (ISO-8601 to the second, "now" while being
    /// seen, null if never seen) and `being_seen` on a surface item. Main-actor
    /// read; formats one timestamp string per surface, with a shared formatter.
    func v2SetSeenFields(_ item: inout [String: Any], panelId: UUID) {
        let tracker = PanelSeenTracker.shared
        item["last_seen_at"] = tracker.lastSeenAt(panelId: panelId)
            .map { Self.seenTimestampFormatter.string(from: $0) } ?? NSNull()
        item["being_seen"] = tracker.isBeingSeen(panelId: panelId)
    }

    /// Set `prompt_cache` on a surface item from the newest source: the last
    /// transcript sweep or a socket report.
    func v2SetPromptCacheField(_ item: inout [String: Any], panelId: UUID) {
        let now = Date()
        item["prompt_cache"] = Self.promptCacheField(
            PromptCacheSources.observation(forPanel: panelId, now: now),
            reportedUnknown: PromptCacheSources.reportsUnknown(forPanel: panelId),
            now: now,
            formatter: Self.seenTimestampFormatter
        )
    }

    /// `prompt_cache`: the agent's prompt cache as of its last model request,
    /// or null when c11 has no evidence (no agent, no request yet, or a harness
    /// whose files say nothing). `basis` is `ttl` for a provider-published
    /// lifetime (Anthropic) and `estimate` for an idle span c11 measured;
    /// `reset` names what replaced the cached prefix early, if anything.
    /// `source` is `transcript` (c11 read the harness's files), `report` (a
    /// plugin or extension reported the request) or `statusline` (the
    /// operator's statusline reported the harness's exact state, with `misses`).
    /// A reporter that cannot tell (a cache warmer is running) gives
    /// `{"state": "unknown", "source": "report"}`.
    nonisolated static func promptCacheField(_ cache: PromptCacheObservation?, reportedUnknown: Bool = false, now: Date,
                                            formatter: ISO8601DateFormatter = ISO8601DateFormatter()) -> Any {
        guard let cache else {
            guard reportedUnknown else { return NSNull() }
            return ["state": "unknown", "source": PromptCacheObservation.Source.report.rawValue] as [String: Any]
        }
        let coldAt = cache.coldAt()
        let seconds: TimeInterval
        switch cache.basis {
        case .ttl(let ttl): seconds = ttl
        case .estimate(let span): seconds = PromptCachePolicy.estimateOverride ?? span
        }
        return [
            "state": now >= coldAt ? "cold" : "warm",
            "basis": cache.isEstimate ? "estimate" : "ttl",
            "lifetime_seconds": Int(seconds),
            "requested_at": formatter.string(from: cache.requestAt),
            "cold_at": formatter.string(from: coldAt),
            "reset": cache.reset.map { reset -> Any in
                switch reset {
                case .modelSwitch: return "model_switch"
                case .effortChange: return "effort_change"
                case .compaction: return "compaction"
                }
            } ?? NSNull(),
            "prompt_tokens": cache.promptTokens.map { $0 as Any } ?? NSNull(),
            "source": cache.source.rawValue,
            "misses": cache.misses.map { $0 as Any } ?? NSNull()
        ] as [String: Any]
    }

    /// v2 dispatch slice for the `surface.*` domain(s).
    /// Byte-identical routing and wire responses to the original processV2Command cases.
    func v2DispatchSurface(_ method: String, id: Any?, params: [String: Any]) -> String {
        switch method {
        case "panel.list":
            return v2Result(id: id, self.v2PanelList(params: params))
        case "panel.current":
            return v2Result(id: id, self.v2PanelCurrent(params: params))
        case "panel.family":
            return v2Result(id: id, self.v2PanelFamily(params: params))
        case "panel.set_custom_color":
            return v2Result(id: id, self.v2PanelSetCustomColor(params: params))
        case "panel.focus":
            return v2Result(id: id, self.v2PanelFocus(params: params))
        case "panel.split":
            return v2Result(id: id, self.v2PanelSplit(params: params))
        case "panel.create":
            return v2Result(id: id, self.v2PanelCreate(params: params))
        case "panel.close":
            return v2Result(id: id, self.v2RejectUnresolvedTargetRefs(params) ?? self.v2PanelClose(params: params))
        case "panel.move":
            return v2Result(id: id, self.v2PanelMove(params: params))
        case "panel.reorder":
            return v2Result(id: id, self.v2PanelReorder(params: params))
        case "panel.drag_to_split":
            return v2Result(id: id, self.v2RejectUnresolvedTargetRefs(params) ?? self.v2PanelDragToSplit(params: params))
        case "panel.refresh":
            return v2Result(id: id, self.v2RejectUnresolvedTargetRefs(params) ?? self.v2PanelRefresh(params: params))
        case "panel.health":
            return v2Result(id: id, self.v2PanelHealth(params: params))
        case "panel.trigger_flash":
            return v2Result(id: id, self.v2PanelTriggerFlash(params: params))
        case "panel.cancel_flash":
            return v2Result(id: id, self.v2PanelCancelFlash(params: params))
        case "panel.set_metadata":
            return v2Result(id: id, self.v2PanelSetMetadata(params: params))
        case "panel.get_metadata":
            return v2Result(id: id, self.v2PanelGetMetadata(params: params))
        case "panel.clear_metadata":
            return v2Result(id: id, self.v2PanelClearMetadata(params: params))
        case "panel.get_titlebar_state":
            return v2Result(id: id, self.v2PanelGetTitleBarState(params: params))
        case "panel.set_titlebar_visibility":
            return v2Result(id: id, self.v2PanelSetTitleBarVisibility(params: params))
        case "panel.set_titlebar_collapsed":
            return v2Result(id: id, self.v2PanelSetTitleBarCollapsed(params: params))
        default:
            return v2Error(id: id, code: "method_not_found", message: "Unknown method")
        }
    }

    private func v2PanelList(params: [String: Any]) -> V2CallResult {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var payload: [String: Any]?
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else { return }

            // Map panel_id -> pane_id and index/selection within that pane.
            var paneByPanelId: [UUID: UUID] = [:]
            var indexInPaneByPanelId: [UUID: Int] = [:]
            var selectedInPaneByPanelId: [UUID: Bool] = [:]
            for paneId in ws.bonsplitController.allPaneIds {
                let bonsplitTabs = ws.bonsplitController.tabs(inPane: paneId)
                let selected = ws.bonsplitController.selectedTab(inPane: paneId)
                for (idx, bonsplitTab) in bonsplitTabs.enumerated() {
                    guard let panelId = ws.tabIdFromBonsplitTabId(bonsplitTab.id) else { continue }
                    paneByPanelId[panelId] = paneId.id
                    indexInPaneByPanelId[panelId] = idx
                    selectedInPaneByPanelId[panelId] = (bonsplitTab.id == selected?.id)
                }
            }

            let focusedSurfaceId = ws.focusedPanelId
            let panels = orderedPanels(in: ws)
            let surfaces: [[String: Any]] = panels.enumerated().map { index, panel in
                let paneUUID = paneByPanelId[panel.id]
                var item: [String: Any] = [
                    "id": panel.id.uuidString,
                    "ref": v2Ref(kind: .surface, uuid: panel.id),
                    "index": index,
                    "type": panel.panelType.rawValue,
                    "title": ws.panelTitle(panelId: panel.id) ?? panel.displayTitle,
                    "focused": panel.id == focusedSurfaceId,
                    "pane_id": v2OrNull(paneUUID?.uuidString),
                    "pane_ref": v2Ref(kind: .pane, uuid: paneUUID),
                    "index_in_pane": v2OrNull(indexInPaneByPanelId[panel.id]),
                    "selected_in_pane": v2OrNull(selectedInPaneByPanelId[panel.id]),
                    "tty": v2OrNull(ws.panelTTYNames[panel.id]),
                    "custom_color": v2OrNull(ws.panelCustomColor(panelId: panel.id))
                ]
                let attention = ws.attentionSnapshot(panelId: panel.id)
                if let reason = attention.flagReason {
                    item["flag"] = [
                        "reason": reason,
                        "kind": attention.flagKind?.jsonObject ?? NSNull()
                    ]
                }
                v2SetSeenFields(&item, panelId: panel.id)
                v2SetPromptCacheField(&item, panelId: panel.id)
                v2SetLocationFields(&item, workspace: ws, panel: panel)
                if let browserPanel = panel as? BrowserPanel {
                    item["developer_tools_visible"] = browserPanel.isDeveloperToolsVisible()
                    item["profile_id"] = browserPanel.profileID.uuidString
                }
                if let markdownPanel = panel as? MarkdownPanel {
                    item["file_path"] = markdownPanel.filePath
                }
                // C11-25 fix DoD #5: expose the SurfaceMetricsSampler
                // snapshot for terminal + browser surfaces so callers
                // (smoke harness, `c11 tree --json`) can verify the
                // CPU/RSS sidebar telemetry without a screenshot. Markdown
                // surfaces have no process-level metric — omit the block.
                // Lookup is a lock-protected dictionary read; safe on
                // main. `cpu_pct` / `rss_mb` are NSNull until the sampler
                // converges (~one tick after pid registration).
                switch panel.panelType {
                case .terminal, .browser:
                    let sample = PanelMetricsSampler.shared.sample(forSurfaceId: panel.id)
                    var metrics: [String: Any] = [
                        "cpu_pct": v2OrNull(sample?.cpuPct),
                        "rss_mb": v2OrNull(sample?.rssMb)
                    ]
                    if let sampledAt = sample?.sampledAt {
                        metrics["sampled_at"] = ISO8601DateFormatter().string(from: sampledAt)
                    } else {
                        metrics["sampled_at"] = NSNull()
                    }
                    item["metrics"] = metrics
                case .markdown:
                    break
                }
                return item
            }

            payload = [
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "panels": surfaces
            ]
        }

        guard let payload else {
            return .err(code: "not_found", message: "Workspace not found", data: nil)
        }
        var out = payload
        let windowId = v2ResolveWindowId(workspaceManager: workspaceManager)
        out["window_id"] = v2OrNull(windowId?.uuidString)
        out["window_ref"] = v2Ref(kind: .window, uuid: windowId)
        return .ok(out)
    }

    private func v2PanelCurrent(params: [String: Any]) -> V2CallResult {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var payload: [String: Any]?
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else { return }

            // Focus can be transiently nil during startup/reparenting; fall back to first
            // ordered panel so callers always get a usable current surface.
            let surfaceId = ws.focusedPanelId ?? orderedPanels(in: ws).first?.id
            let paneId = surfaceId.flatMap { ws.paneId(forPanelId: $0)?.id }
            let windowId = v2ResolveWindowId(workspaceManager: workspaceManager)

            payload = [
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": v2OrNull(paneId?.uuidString),
                "pane_ref": v2Ref(kind: .pane, uuid: paneId),
                "surface_id": v2OrNull(surfaceId?.uuidString),
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                "surface_type": v2OrNull(surfaceId.flatMap { ws.panels[$0]?.panelType.rawValue }),
                "custom_color": v2OrNull(surfaceId.flatMap { ws.panelCustomColor(panelId: $0) })
            ]
        }

        guard let payload else {
            return .err(code: "not_found", message: "Workspace not found", data: nil)
        }
        return .ok(payload)
    }

    private func v2PanelFamily(params: [String: Any]) -> V2CallResult {
        guard let selectedPanelId = v2UUID(params, "panel_id") ?? v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid panel_id", data: nil)
        }
        let relayScope = SocketCommandContext.current?.relayReadScope
        return v2MainSync {
            guard var family = PanelLineage.shared.family(startingAt: selectedPanelId) else {
                return .err(code: "panel_lineage_not_found", message: "Panel lineage not found", data: [
                    "panel_id": selectedPanelId.uuidString,
                    "panel_ref": v2Ref(kind: .surface, uuid: selectedPanelId)
                ])
            }
            // C11H-371: a relayed family keeps the caller's workspace, plus the
            // caller's own parent wherever it is (`mailbox send --to-parent`).
            var routingOnly: Set<UUID> = []
            var kept: Set<UUID>? = nil
            if let relayScope {
                let parent = family.nodes.first { $0.id == relayScope.panel }?.parentPanelId
                family.nodes = family.nodes.filter { $0.workspaceId == relayScope.workspace || $0.id == parent }
                let ids = Set(family.nodes.map(\.id))
                kept = ids
                routingOnly = Set(family.nodes.filter { $0.workspaceId != relayScope.workspace }.map(\.id))
                for index in family.nodes.indices where family.nodes[index].parentPanelId.map({ !ids.contains($0) }) ?? false {
                    family.nodes[index].parentPanelId = nil
                }
                if !ids.contains(family.rootId) {
                    var root = selectedPanelId
                    var seen: Set<UUID> = [root]
                    while let up = family.nodes.first(where: { $0.id == root })?.parentPanelId, seen.insert(up).inserted { root = up }
                    family.rootId = root
                }
            }
            let iso = ISO8601DateFormatter()
            let nodes: [[String: Any]] = family.nodes.map { node in
                if routingOnly.contains(node.id) {
                    return [
                        "id": node.id.uuidString,
                        "ref": v2Ref(kind: .surface, uuid: node.id),
                        "parent_panel_id": NSNull(),
                        "parent_panel_ref": NSNull(),
                        "state": node.isClosed ? "closed" : "live",
                        "workspace_id": node.workspaceId.uuidString,
                        "workspace_ref": v2Ref(kind: .workspace, uuid: node.workspaceId)
                    ]
                }
                let attention = PanelMetadataStore.shared.attentionSnapshot(
                    workspaceId: node.workspaceId,
                    surfaceId: node.id
                )
                return [
                    "id": node.id.uuidString,
                    "ref": v2Ref(kind: .surface, uuid: node.id),
                    "parent_panel_id": v2OrNull(node.parentPanelId?.uuidString),
                    "parent_panel_ref": v2Ref(kind: .surface, uuid: node.parentPanelId),
                    "origin": node.origin.rawValue,
                    "origin_detail": v2OrNull(node.originDetail),
                    "created_at": v2OrNull(node.createdAt.map { PanelLineageNode.localTimestamp($0) }),
                    "title": node.lastTitle,
                    "type": node.panelType,
                    "state": node.isClosed ? "closed" : "live",
                    "agent_type": v2OrNull(node.agentType),
                    "delegated": attention.delegated,
                    "delegated_by": v2OrNull(attention.delegatedBy.flatMap { kept == nil || kept?.contains($0) == true ? $0.uuidString : nil }),
                    "closed_at": v2OrNull(node.closedAt.map { iso.string(from: $0) }),
                    "workspace_id": node.workspaceId.uuidString,
                    "workspace_ref": v2Ref(kind: .workspace, uuid: node.workspaceId),
                    "workspace_title": node.workspaceTitle
                ]
            }
            return .ok([
                "version": 1,
                "selected_panel_id": selectedPanelId.uuidString,
                "selected_panel_ref": v2Ref(kind: .surface, uuid: selectedPanelId),
                "root_panel_id": family.rootId.uuidString,
                "root_panel_ref": v2Ref(kind: .surface, uuid: family.rootId),
                "nodes": nodes
            ])
        }
    }

    private func v2PanelSetCustomColor(params: [String: Any]) -> V2CallResult {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid panel_id", data: nil)
        }

        let clear = (params["clear"] as? Bool) ?? false
        let hex = params["hex"] as? String

        if !clear && hex == nil {
            return .err(code: "invalid_params", message: "Provide either 'hex' or 'clear=true'", data: nil)
        }
        if clear && hex != nil {
            return .err(code: "invalid_params", message: "'clear' and 'hex' are mutually exclusive", data: nil)
        }
        if !clear, let hex, WorkspaceColorSettings.resolvedColorHex(hex) == nil {
            return .err(
                code: "invalid_params",
                message: "Invalid color (use #RRGGBB or a palette name: \(WorkspaceColorSettings.paletteNameList()))",
                data: ["hex": hex]
            )
        }

        var applied: String? = nil
        var workspaceUUID: UUID? = nil
        var found = false
        v2MainSync {
            guard let workspace = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else { return }
            guard workspace.panels[surfaceId] != nil else { return }
            workspaceUUID = workspace.id
            found = true
            if clear {
                workspace.setPanelCustomColor(panelId: surfaceId, color: nil)
                applied = nil
            } else if let hex {
                workspace.setPanelCustomColor(panelId: surfaceId, color: hex)
                applied = workspace.panelCustomColor(panelId: surfaceId)
            }
        }

        guard found else {
            return .err(code: "not_found", message: "Panel not found", data: [
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId)
            ])
        }

        return .ok([
            "workspace_id": v2OrNull(workspaceUUID?.uuidString),
            "workspace_ref": v2Ref(kind: .workspace, uuid: workspaceUUID),
            "surface_id": surfaceId.uuidString,
            "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
            "custom_color": v2OrNull(applied),
            "cleared": clear
        ])
    }

    private func v2PanelFocus(params: [String: Any]) -> V2CallResult {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid panel_id", data: nil)
        }

        var result: V2CallResult = .err(code: "not_found", message: "Panel not found", data: ["surface_id": surfaceId.uuidString])
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }



            guard ws.panels[surfaceId] != nil else {
                result = .err(code: "not_found", message: "Panel not found", data: ["surface_id": surfaceId.uuidString])
                return
            }

            ws.focusPanel(surfaceId)
            result = .ok(["workspace_id": ws.id.uuidString, "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id), "surface_id": surfaceId.uuidString, "surface_ref": v2Ref(kind: .surface, uuid: surfaceId), "window_id": v2OrNull(v2ResolveWindowId(workspaceManager: workspaceManager)?.uuidString), "window_ref": v2Ref(kind: .window, uuid: v2ResolveWindowId(workspaceManager: workspaceManager))])
        }
        return result
    }

    /// Validate startup input before any layout or terminal mutation. Admission
    /// shares the advertised capability policy; absent/blank input stays inert.
    func v2ResolveCreateInitialInput(
        params: [String: Any],
        panelType: String? = nil,
        hasLayout: Bool = false,
        resolved: inout String?
    ) -> V2CallResult? {
        resolved = nil
        if let raw = params["initial_input"], !(raw is String) {
            return .err(
                code: "invalid_params",
                message: String(localized: "socket.create.initialInput.invalidType", defaultValue: "initial_input must be a string"),
                data: nil
            )
        }
        let decision = CreateInitialInput.decide(
            raw: params["initial_input"] as? String, panelType: panelType, hasLayout: hasLayout
        )
        if let message = decision.errorMessage(panelType: panelType) {
            return .err(code: "invalid_params", message: message, data: nil)
        }
        guard let input = decision.queuedInput else { return nil }
        do {
            resolved = try CapabilityFeatures.current.dispatch(.initialInput) { input }
            return nil
        } catch {
            return .err(
                code: "unavailable",
                message: String(localized: "socket.create.initialInput.unavailable", defaultValue: "create.initial_input is unavailable"),
                data: ["feature": CapabilityFeatures.ID.initialInput.rawValue]
            )
        }
    }

    func v2PanelSplit(params: [String: Any]) -> V2CallResult {
        v2RefreshKnownRefs()
        if let error = v2RejectUnresolvedTargetRefs(params) { return error }
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let directionStr = v2String(params, "direction"),
              let direction = parseSplitDirection(directionStr) else {
            return .err(code: "invalid_params", message: "Missing or invalid direction (left|right|up|down)", data: nil)
        }
        let titleSeed = v2String(params, "title")
        let force = splitForceFlag(params)
        var initialInput: String?
        if let error = v2ResolveCreateInitialInput(params: params, panelType: "terminal", resolved: &initialInput) {
            return error
        }

        // Validate the optional --cwd override server-side before spawning so a
        // bad path returns a clear error instead of silently landing in $HOME.
        var cwdOverride: String?
        if let err = v2ResolveCwdParam(params, resolved: &cwdOverride) {
            return err
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to create split", data: nil)
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let targetSurfaceId: UUID? = v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let targetSurfaceId else {
                result = .err(code: "not_found", message: "No focused panel", data: nil)
                return
            }
            guard ws.panels[targetSurfaceId] != nil else {
                result = .err(code: "not_found", message: "Panel not found", data: ["surface_id": targetSurfaceId.uuidString])
                return
            }

            v2MaybeFocusWindow(for: workspaceManager)
            v2MaybeSelectWorkspace(workspaceManager, workspace: ws)

            // new-split always creates a terminal.
            let plan = self.planSizeAwareSplit(ws: ws, sourcePanelId: targetSurfaceId, requested: direction, newIsTerminal: true, force: force)
            switch plan {
            case .refuse(let message, let data):
                result = .err(code: "pane_too_small", message: message, data: data)

            case .panel(let paneId, let warning):
                // C11H-391: demoted to a panel beside a terminal whose machine's
                // link c11 won't use, it is refused as the split would be.
                if let refusal = ws.hcSplitRefusal(from: targetSurfaceId, explicitCwd: cwdOverride) {
                    result = Self.v2MachineError(refusal)
                    return
                }
                guard let panel = PanelLineage.shared.withCreator(self.v2UUID(params, "caller_panel_id"), operation: {
                    // Ticket 12: demoted to a panel, it still runs on the source's machine.
                    ws.newTerminalSurface(inPane: paneId, focus: self.v2FocusAllowed(), workingDirectory: cwdOverride, initialInput: initialInput,
                                          machine: ws.hcSplitTarget(from: targetSurfaceId, explicitCwd: cwdOverride).map { .restored($0) } ?? .local)
                }) else {
                    result = .err(code: "internal_error", message: "Failed to create panel", data: nil)
                    return
                }
                self.v2SeedPaneTitle(workspaceId: ws.id, paneUUID: paneId.id, title: titleSeed)
                let windowId = self.v2ResolveWindowId(workspaceManager: workspaceManager)
                var ok: [String: Any] = [
                    "window_id": self.v2OrNull(windowId?.uuidString),
                    "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                    "workspace_id": ws.id.uuidString,
                    "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                    "pane_id": paneId.id.uuidString,
                    "pane_ref": self.v2Ref(kind: .pane, uuid: paneId.id),
                    "surface_id": panel.id.uuidString,
                    "surface_ref": self.v2Ref(kind: .surface, uuid: panel.id),
                    "type": self.v2OrNull(ws.panels[panel.id]?.panelType.rawValue)
                ]
                if initialInput != nil { ok["initial_input"] = "queued" }
                self.annotateSizeOutcome(&ok, requested: direction, applied: direction, becamePanel: true, warning: warning)
                result = .ok(ok)

            case .split(let actualDirection, let requested, let warning):
                if let newId = PanelLineage.shared.withCreator(self.v2UUID(params, "caller_panel_id"), operation: {
                    workspaceManager.newSplit(workspaceId: ws.id, surfaceId: targetSurfaceId, direction: actualDirection, workingDirectory: cwdOverride, initialInput: initialInput, machine: .inherit)
                }) {
                    let paneUUID = ws.paneId(forPanelId: newId)?.id
                    // Seed pane title atomic with pane id becoming valid.
                    self.v2SeedPaneTitle(workspaceId: ws.id, paneUUID: paneUUID, title: titleSeed)
                    let windowId = self.v2ResolveWindowId(workspaceManager: workspaceManager)
                    var ok: [String: Any] = [
                        "window_id": self.v2OrNull(windowId?.uuidString),
                        "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                        "workspace_id": ws.id.uuidString,
                        "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                        "pane_id": self.v2OrNull(paneUUID?.uuidString),
                        "pane_ref": self.v2Ref(kind: .pane, uuid: paneUUID),
                        "surface_id": newId.uuidString,
                        "surface_ref": self.v2Ref(kind: .surface, uuid: newId),
                        "type": self.v2OrNull(ws.panels[newId]?.panelType.rawValue)
                    ]
                    if initialInput != nil { ok["initial_input"] = "queued" }
                    self.annotateSizeOutcome(&ok, requested: requested, applied: actualDirection, becamePanel: false, warning: warning)
                    result = .ok(ok)
                } else if let refusal = ws.lastHCRemoteRefusal {
                    // C11H-391 (Opus on #382): a split of a terminal whose machine's link c11 won't use.
                    result = Self.v2MachineError(refusal)
                } else {
                    result = .err(code: "internal_error", message: "Failed to create split", data: nil)
                }
            }
        }
        return result
    }

    private func v2PanelCreate(params: [String: Any]) -> V2CallResult {
        if let url = v2String(params, "url"), PanelLinkTarget.isLink(url) {
            PanelLinkActivation.log(target: url, origin: "socket", activation: "refused", result: "direct_load_refused")
            return .err(code: "operator_activation_required", message: PanelLinkNotice.activation.text, data: nil)
        }
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        let panelType = v2PanelType(params, "type") ?? .terminal
        if let denial = v2PanelTypeDenial(panelType) { return denial }
        var initialInput: String?
        if let error = v2ResolveCreateInitialInput(params: params, panelType: panelType.rawValue, resolved: &initialInput) {
            return error
        }
        let urlStr = v2String(params, "url")
        let url = urlStr.flatMap { URL(string: $0) }
        let filePath = v2String(params, "file")
        let hasProfileArgument = params.keys.contains("profile")
        if hasProfileArgument, panelType != .browser {
            return .err(
                code: "invalid_params",
                message: String(localized: "browser.profile.error.browserOnly", defaultValue: "--profile is only valid for browser panels"),
                data: nil
            )
        }

        // Validate and resolve markdown file path
        var resolvedMarkdownPath: String?
        if panelType == .markdown {
            if let err = v2ValidateMarkdownPath(filePath, context: "panel", resolved: &resolvedMarkdownPath) {
                return err
            }
        }

        // Optional --cwd: validated off-main so a bad path errors instead of
        // landing elsewhere. Omitted (or `inherit`) takes the workspace's
        // new-surface rule: root, then the pane's terminal cwd, then home.
        // Ticket 12: --on <machine>. A remote --cwd is a path on that machine.
        let machineParam: V2MachineParam
        switch v2ResolveMachineParam(params, panelType: panelType) {
        case .failure(let error): return error
        case .success(let value): machineParam = value
        }
        var cwdOverride: String?
        if machineParam.isRemote {
            cwdOverride = machineParam.remoteCwd
        } else if let err = v2ResolveCwdParam(params, resolved: &cwdOverride) {
            return err
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to create panel", data: nil)
        guard v2MainSyncWithDeadline({
            guard let ws = self.v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            var preferredProfileID: UUID?
            var sticksAsPreferred = true
            switch self.v2ResolveBrowserProfileParam(params: params) {
            case .none:
                break
            case .error(let error):
                result = error
                return
            case .profile(let profile):
                guard !ws.isRemoteWorkspace else {
                    result = .err(code: "invalid_params", message: String(localized: "browser.profile.error.remoteUnsupported", defaultValue: "Browser profiles are not supported in remote workspaces"), data: nil)
                    return
                }
                guard !BrowserProfileStore.shared.isReserved(profile.id) else {
                    result = self.v2BrowserProfileError(.busy)
                    return
                }
                preferredProfileID = profile.id
                sticksAsPreferred = false
            }
            // Caller may pass focus: false to opt out of focus (--no-focus in CLI).
            // surface.create is NOT in focusIntentV2Methods, so v2FocusAllowed returns false
            // regardless of callerWantsFocus. The focus param is accepted for forward-compatibility
            // if surface.create is added to focusIntentV2Methods in the future.
            let callerWantsFocus = self.v2Bool(params, "focus") ?? true
            let focus = self.v2FocusAllowed(requested: callerWantsFocus)
            if focus {
                self.v2MaybeFocusWindow(for: workspaceManager)
                self.v2MaybeSelectWorkspace(workspaceManager, workspace: ws)
            }

            let paneUUID = self.v2UUID(params, "pane_id")
            let paneId: PaneID? = {
                if let paneUUID {
                    return ws.bonsplitController.allPaneIds.first(where: { $0.id == paneUUID })
                }
                // Default to the caller's own area when it lives in this workspace.
                if let callerPanelId = self.v2UUID(params, "caller_panel_id"),
                   let callerPane = ws.paneId(forPanelId: callerPanelId) {
                    return callerPane
                }
                return ws.bonsplitController.focusedPaneId
            }()

            guard let paneId else {
                result = .err(code: "not_found", message: "Area not found", data: nil)
                return
            }

            let newPanelId: UUID?
            newPanelId = PanelLineage.shared.withCreator(self.v2UUID(params, "caller_panel_id")) {
                switch panelType {
                case .browser:
                    return ws.newBrowserSurface(
                        inPane: paneId,
                        url: url,
                        focus: focus,
                        preferredProfileID: preferredProfileID,
                        sticksAsPreferred: sticksAsPreferred
                    )?.id
                case .markdown:
                    return ws.newMarkdownPanel(inPane: paneId, filePath: resolvedMarkdownPath!, focus: focus)?.id
                case .terminal:
                    return ws.newTerminalSurface(inPane: paneId, focus: focus, workingDirectory: cwdOverride,
                                                 initialInput: initialInput, machine: machineParam.request)?.id
                }
            }

            guard let newPanelId else {
                result = .err(code: "internal_error", message: "Failed to create panel", data: nil)
                return
            }

            let windowId = self.v2ResolveWindowId(workspaceManager: workspaceManager)
            var ok: [String: Any] = [
                "window_id": self.v2OrNull(windowId?.uuidString),
                "window_ref": self.v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": self.v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": paneId.id.uuidString,
                "pane_ref": self.v2Ref(kind: .pane, uuid: paneId.id),
                "surface_id": newPanelId.uuidString,
                "surface_ref": self.v2Ref(kind: .surface, uuid: newPanelId),
                "type": panelType.rawValue
            ]
            if let browserProfileID = ws.browserPanel(for: newPanelId)?.profileID {
                ok["profile_id"] = browserProfileID.uuidString
            }
            if initialInput != nil { ok["initial_input"] = "queued" }
            if let machine = ws.terminalPanel(for: newPanelId)?.hcRemoteTarget?.machine { ok["machine"] = machine }
            result = .ok(ok)
        }) != nil else {
            return .err(code: "main_thread_timeout", message: "main thread did not respond within deadline", data: nil)
        }
        return result
    }

    func v2PanelClose(params: [String: Any]) -> V2CallResult {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to close panel", data: nil)
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }

            let surfaceId = v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused panel", data: nil)
                return
            }

            guard let panel = ws.panels[surfaceId] else {
                result = .err(code: "not_found", message: "Panel not found", data: ["surface_id": surfaceId.uuidString])
                return
            }

            // Capture the live title and ref before any close side effects.
            // Callers can pair --expect-title with a saved ref to avoid closing
            // a different panel after a stale lookup.
            let surfaceRef = v2Ref(kind: .surface, uuid: surfaceId)
            let panelTitle = ws.panelTitle(panelId: surfaceId) ?? panel.displayTitle
            if let rawExpectedTitle = params["expected_title"] {
                guard let expectedTitle = rawExpectedTitle as? String else {
                    result = .err(
                        code: "invalid_params",
                        message: String(localized: "cli.close.panel.expectTitleMustBeString", defaultValue: "expected_title must be a string"),
                        data: nil
                    )
                    return
                }
                guard expectedTitle == panelTitle else {
                    let message = String(format: String(
                        localized: "cli.close.panel.expectTitleMismatch",
                        defaultValue: "Panel title mismatch for %@: expected %@, found %@. Nothing was closed."
                    ), surfaceRef as? String ?? String(describing: surfaceRef), expectedTitle, panelTitle)
                    result = .err(
                        code: "title_mismatch",
                        message: message,
                        data: [
                            "surface_id": surfaceId.uuidString,
                            "surface_ref": surfaceRef,
                            "expected_title": expectedTitle,
                            "actual_title": panelTitle,
                        ]
                    )
                    return
                }
            }

            if ws.panels.count <= 1 {
                result = .err(code: "invalid_state", message: "Cannot close the last panel", data: nil)
                return
            }

            if let refusal = Self.heldPageRefusal(closing: [surfaceId]) { result = refusal; return }

            // C11H-24: read before the close removes the panel. The end itself
            // runs in the explicit-close path; `panel.end_status` reports it.
            let endsSession = HCSessionEnd.coordinator != nil && ws.closeHoldsHCSession(panelIds: [surfaceId])
            // C11H-104: keep using the ref captured before close. The close
            // releases its durable number, and a ref minted afterwards is the
            // next ordinal (it printed `OK panel:146` for `panel:145`).
            // Socket API must be non-interactive: bypass close-confirmation gating.
            ws.closePanel(surfaceId, force: true)
            result = .ok([
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": surfaceRef,
                "surface_title": panelTitle,
                "window_id": v2OrNull(v2ResolveWindowId(workspaceManager: workspaceManager)?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: v2ResolveWindowId(workspaceManager: workspaceManager)),
                "session_end": endsSession ? "requested" : "none",
            ])
        }
        return result
    }

    private func v2PanelDragToSplit(params: [String: Any]) -> V2CallResult {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid panel_id", data: nil)
        }
        guard let directionStr = v2String(params, "direction"),
              let direction = parseSplitDirection(directionStr) else {
            return .err(code: "invalid_params", message: "Missing or invalid direction (left|right|up|down)", data: nil)
        }

        let orientation: SplitOrientation = direction.isHorizontal ? .horizontal : .vertical
        let insertFirst = (direction == .left || direction == .up)

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to move panel", data: nil)
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            guard ws.bonsplitTabIdFromTabId(surfaceId) != nil else {
                result = .err(code: "not_found", message: "Panel not found", data: ["surface_id": surfaceId.uuidString])
                return
            }
            // AppKit/Bonsplit layout and focus state belong on main.
            guard let newPaneId = ws.movePanelToSplitPreservingFocus(
                surfaceId,
                orientation: orientation,
                insertFirst: insertFirst
            ) else {
                // C11H-391: a move that would empty the area beside a terminal c11 can't open.
                if let refusal = ws.lastHCRemoteRefusal { result = Self.v2MachineError(refusal); return }
                result = .err(code: "internal_error", message: "Failed to split area", data: nil)
                return
            }
            let windowId = v2ResolveWindowId(workspaceManager: workspaceManager)
            result = .ok([
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                "pane_id": newPaneId.id.uuidString,
                "pane_ref": v2Ref(kind: .pane, uuid: newPaneId.id)
            ])
        }
        return result
    }

    func v2PanelMove(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid panel_id", data: nil)
        }

        let requestedPaneUUID = v2UUID(params, "pane_id")
        let requestedWorkspaceUUID = v2UUID(params, "workspace_id")
        let requestedWindowUUID = v2UUID(params, "window_id")
        let beforeSurfaceId = v2UUID(params, "before_surface_id")
        let afterSurfaceId = v2UUID(params, "after_surface_id")
        let explicitIndex = v2Int(params, "index")
        let focus = v2FocusAllowed(requested: v2Bool(params, "focus") ?? false)

        let anchorCount = (beforeSurfaceId != nil ? 1 : 0) + (afterSurfaceId != nil ? 1 : 0)
        if anchorCount > 1 {
            return .err(code: "invalid_params", message: "Specify at most one of before_panel_id or after_panel_id", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to move panel", data: nil)
        v2MainSync {
            guard let app = AppDelegate.shared else {
                result = .err(code: "unavailable", message: "AppDelegate not available", data: nil)
                return
            }

            guard let source = app.locateSurface(surfaceId: surfaceId),
                  let sourceWorkspace = source.workspaceManager.workspaces.first(where: { $0.id == source.workspaceId }) else {
                result = .err(code: "not_found", message: "Panel not found", data: ["surface_id": surfaceId.uuidString])
                return
            }

            let sourcePane = sourceWorkspace.paneId(forPanelId: surfaceId)
            let sourceIndex = sourceWorkspace.indexInPane(forPanelId: surfaceId)

            var targetWindowId = source.windowId
            var targetWorkspaceManager = source.workspaceManager
            var targetWorkspace = sourceWorkspace
            var targetPane = sourcePane ?? sourceWorkspace.bonsplitController.focusedPaneId ?? sourceWorkspace.bonsplitController.allPaneIds.first
            var targetIndex = explicitIndex

            if let anchorSurfaceId = beforeSurfaceId ?? afterSurfaceId {
                guard let anchor = app.locateSurface(surfaceId: anchorSurfaceId),
                      let anchorWorkspace = anchor.workspaceManager.workspaces.first(where: { $0.id == anchor.workspaceId }),
                      let anchorPane = anchorWorkspace.paneId(forPanelId: anchorSurfaceId),
                      let anchorIndex = anchorWorkspace.indexInPane(forPanelId: anchorSurfaceId) else {
                    result = .err(code: "not_found", message: "Anchor panel not found", data: ["surface_id": anchorSurfaceId.uuidString])
                    return
                }
                targetWindowId = anchor.windowId
                targetWorkspaceManager = anchor.workspaceManager
                targetWorkspace = anchorWorkspace
                targetPane = anchorPane
                targetIndex = (beforeSurfaceId != nil) ? anchorIndex : (anchorIndex + 1)
            } else if let paneUUID = requestedPaneUUID {
                guard let located = v2LocatePane(paneUUID) else {
                    result = .err(code: "not_found", message: "Area not found", data: ["pane_id": paneUUID.uuidString])
                    return
                }
                targetWindowId = located.windowId
                targetWorkspaceManager = located.workspaceManager
                targetWorkspace = located.workspace
                targetPane = located.paneId
            } else if let workspaceUUID = requestedWorkspaceUUID {
                guard let tm = app.workspaceManagerFor(workspaceId: workspaceUUID),
                      let ws = tm.workspaces.first(where: { $0.id == workspaceUUID }) else {
                    result = .err(code: "not_found", message: "Workspace not found", data: ["workspace_id": workspaceUUID.uuidString])
                    return
                }
                targetWorkspaceManager = tm
                targetWorkspace = ws
                targetWindowId = app.windowId(for: tm) ?? targetWindowId
                targetPane = ws.bonsplitController.focusedPaneId ?? ws.bonsplitController.allPaneIds.first
            } else if let windowUUID = requestedWindowUUID {
                guard let tm = app.workspaceManagerFor(windowId: windowUUID) else {
                    result = .err(code: "not_found", message: "Window not found", data: ["window_id": windowUUID.uuidString])
                    return
                }
                targetWindowId = windowUUID
                targetWorkspaceManager = tm
                guard let selectedWorkspaceId = tm.selectedWorkspaceId,
                      let ws = tm.workspaces.first(where: { $0.id == selectedWorkspaceId }) else {
                    result = .err(code: "not_found", message: "Target window has no selected workspace", data: ["window_id": windowUUID.uuidString])
                    return
                }
                targetWorkspace = ws
                targetPane = ws.bonsplitController.focusedPaneId ?? ws.bonsplitController.allPaneIds.first
            }

            guard let destinationPane = targetPane else {
                result = .err(code: "not_found", message: "No destination area", data: nil)
                return
            }

            if targetWorkspace.id == sourceWorkspace.id {
                guard sourceWorkspace.moveSurface(panelId: surfaceId, toPane: destinationPane, atIndex: targetIndex, focus: focus) else {
                    result = .err(code: "internal_error", message: "Failed to move panel", data: nil)
                    return
                }
                result = .ok([
                    "window_id": targetWindowId.uuidString,
                    "window_ref": v2Ref(kind: .window, uuid: targetWindowId),
                    "workspace_id": targetWorkspace.id.uuidString,
                    "workspace_ref": v2Ref(kind: .workspace, uuid: targetWorkspace.id),
                    "pane_id": destinationPane.id.uuidString,
                    "pane_ref": v2Ref(kind: .pane, uuid: destinationPane.id),
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": v2Ref(kind: .surface, uuid: surfaceId)
                ])
                return
            }

            guard let transfer = sourceWorkspace.detachPanel(panelId: surfaceId) else {
                result = .err(code: "internal_error", message: "Failed to detach panel", data: nil)
                return
            }

            if targetWorkspace.attachDetachedPanel(transfer, inPane: destinationPane, atIndex: targetIndex, focus: focus) == nil {
                // Roll back to source workspace if attach fails.
                let rollbackPane = sourcePane.flatMap { sp in sourceWorkspace.bonsplitController.allPaneIds.first(where: { $0 == sp }) }
                    ?? sourceWorkspace.bonsplitController.focusedPaneId
                    ?? sourceWorkspace.bonsplitController.allPaneIds.first
                if let rollbackPane {
                    _ = sourceWorkspace.attachDetachedPanel(transfer, inPane: rollbackPane, atIndex: sourceIndex, focus: focus)
                }
                result = .err(code: "internal_error", message: "Failed to attach panel to destination", data: nil)
                return
            }

            if focus {
                _ = app.focusMainWindow(windowId: targetWindowId)
                setActiveWorkspaceManager(targetWorkspaceManager)
                targetWorkspaceManager.selectWorkspace(targetWorkspace)
            }

            result = .ok([
                "window_id": targetWindowId.uuidString,
                "window_ref": v2Ref(kind: .window, uuid: targetWindowId),
                "workspace_id": targetWorkspace.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: targetWorkspace.id),
                "pane_id": destinationPane.id.uuidString,
                "pane_ref": v2Ref(kind: .pane, uuid: destinationPane.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId)
            ])
        }

        return result
    }

    private func v2PanelReorder(params: [String: Any]) -> V2CallResult {
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid panel_id", data: nil)
        }

        let index = v2Int(params, "index")
        let beforeSurfaceId = v2UUID(params, "before_surface_id")
        let afterSurfaceId = v2UUID(params, "after_surface_id")
        let targetCount = (index != nil ? 1 : 0) + (beforeSurfaceId != nil ? 1 : 0) + (afterSurfaceId != nil ? 1 : 0)
        if targetCount != 1 {
            return .err(code: "invalid_params", message: "Specify exactly one of index, before_panel_id, or after_panel_id", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to reorder panel", data: nil)
        v2MainSync {
            guard let app = AppDelegate.shared,
                  let located = app.locateSurface(surfaceId: surfaceId),
                  let ws = located.workspaceManager.workspaces.first(where: { $0.id == located.workspaceId }),
                  let sourcePane = ws.paneId(forPanelId: surfaceId) else {
                result = .err(code: "not_found", message: "Panel not found", data: ["surface_id": surfaceId.uuidString])
                return
            }

            let targetIndex: Int
            if let index {
                targetIndex = index
            } else if let beforeSurfaceId {
                guard let anchorPane = ws.paneId(forPanelId: beforeSurfaceId),
                      anchorPane == sourcePane,
                      let anchorIndex = ws.indexInPane(forPanelId: beforeSurfaceId) else {
                    result = .err(code: "invalid_params", message: "Anchor panel must be in the same area", data: nil)
                    return
                }
                targetIndex = anchorIndex
            } else if let afterSurfaceId {
                guard let anchorPane = ws.paneId(forPanelId: afterSurfaceId),
                      anchorPane == sourcePane,
                      let anchorIndex = ws.indexInPane(forPanelId: afterSurfaceId) else {
                    result = .err(code: "invalid_params", message: "Anchor panel must be in the same area", data: nil)
                    return
                }
                targetIndex = anchorIndex + 1
            } else {
                result = .err(code: "invalid_params", message: "Missing reorder target", data: nil)
                return
            }

            guard ws.reorderSurface(panelId: surfaceId, toIndex: targetIndex) else {
                result = .err(code: "internal_error", message: "Failed to reorder panel", data: nil)
                return
            }

            result = .ok([
                "window_id": located.windowId.uuidString,
                "window_ref": v2Ref(kind: .window, uuid: located.windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": sourcePane.id.uuidString,
                "pane_ref": v2Ref(kind: .pane, uuid: sourcePane.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId)
            ])
        }

        return result
    }

    private func v2PanelRefresh(params: [String: Any]) -> V2CallResult {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        var result: V2CallResult = .ok(["refreshed": 0])
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            var refreshedCount = 0
            for panel in ws.panels.values {
                if let terminalPanel = panel as? TerminalPanel {
                    terminalPanel.surface.forceRefresh(reason: "terminalController.v2SurfaceRefresh")
                    refreshedCount += 1
                }
            }
            let windowId = v2ResolveWindowId(workspaceManager: workspaceManager)
            result = .ok(["window_id": v2OrNull(windowId?.uuidString), "window_ref": v2Ref(kind: .window, uuid: windowId), "workspace_id": ws.id.uuidString, "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id), "refreshed": refreshedCount])
        }
        return result
    }

    private func v2PanelHealth(params: [String: Any]) -> V2CallResult {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var payload: [String: Any]?
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else { return }
            let panels = orderedPanels(in: ws)
            let items: [[String: Any]] = panels.enumerated().map { index, panel in
                var inWindow: Any = NSNull()
                if let tp = panel as? TerminalPanel {
                    inWindow = tp.surface.isViewInWindow
                } else if let bp = panel as? BrowserPanel {
                    inWindow = bp.webView.window != nil
                }
                return [
                    "index": index,
                    "id": panel.id.uuidString,
                    "ref": v2Ref(kind: .surface, uuid: panel.id),
                    "type": panel.panelType.rawValue,
                    "in_window": inWindow
                ]
            }
            let windowId = v2ResolveWindowId(workspaceManager: workspaceManager)
            payload = [
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "panels": items,
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId)
            ]
        }

        guard let payload else {
            return .err(code: "not_found", message: "Workspace not found", data: nil)
        }
        return .ok(payload)
    }

    // C11-26: surface.send_text runs on the socket worker thread (per
    // SocketCommandExecutionPolicy.socketWorker) so it cannot deadlock the main
    // queue when the surface is not yet attached. Phase A resolves refs on
    // @MainActor (no notification waits inside, so it cannot deadlock). Phase B
    // either sends immediately on @MainActor when the surface was already
    // attached, or waits for it on the worker thread via
    // waitForTerminalSurfaceOffMain (a parallel helper, not the legacy
    // v2AwaitCallback — repointing v2AwaitCallback's many @MainActor callers is
    // out of scope per ticket non-goals; this helper avoids touching them) and
    // then re-hops to @MainActor for the actual send.
    nonisolated func v2PanelSendText(params: [String: Any]) -> V2CallResult {
        guard let text = params["text"] as? String else {
            return .err(code: "invalid_params", message: "Missing text", data: nil)
        }
        // C11-108: `submit` defaults to true so `c11 send "..."` types the text AND
        // submits it in one call. Callers building a partial line that should not
        // execute (e.g. typing `cd ` then more) pass `submit: false` (CLI:
        // `--no-submit`) and follow with explicit `c11 send-key enter` when ready.
        // For an attached surface, the synthetic Return fires on the same @MainActor
        // turn that delivered the text. For the queueing fallback (surface not yet
        // attached) the trailing `\r` is appended to the queued payload so the
        // flush on attach submits the line.
        let commandStarted = Date()   // C11H-298: the send's whole answer stays inside the CLI's deadline.
        let submit = v2Bool(params, "submit") ?? true
        let preserveNewlines = v2Bool(params, "preserve_newlines") ?? false
        if preserveNewlines {
            // Raw admission and capabilities discovery consume the same policy.
            // Validate off-main before resolving a target or queueing any bytes.
            guard CapabilityFeatures.current.supports(.rawSend) else {
                return .err(code: "unsupported_feature", message: String(
                    localized: "socket.send.raw_unavailable", defaultValue: "Raw/paste delivery is unavailable."
                ), data: ["feature": CapabilityFeatures.ID.rawSend.rawValue])
            }
            guard !text.isEmpty else {
                return .err(code: "invalid_params", message: String(
                    localized: "cli.send.text_required", defaultValue: "send requires text"
                ), data: nil)
            }
        }

        let phaseASema = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var hcManaged = false
        nonisolated(unsafe) var phaseAOutcome: PanelSendPhaseAOutcome = .err(.err(code: "internal_error", message: "Failed to send text", data: nil))
        Task { @MainActor in
            defer { phaseASema.signal() }
            phaseAOutcome = resolveSurfaceSendTargets(params: params)
            if case .ok(let resolved) = phaseAOutcome {
                hcManaged = resolved.terminalPanel.surface.usesPersistentHCInput
            }
        }
        phaseASema.wait()

        let resolved: PanelSendPhaseAResolved
        switch phaseAOutcome {
        case .err(let err):
            return err
        case .ok(let r):
            resolved = r
        }

        if hcManaged {
            return v2SendHCText(text, submit: submit, preserveNewlines: preserveNewlines,
                allowUnguarded: v2Bool(params, "allow_unguarded") ?? false, resolved: resolved,
                started: commandStarted)
        }

        #if DEBUG
        let sendStart = ProcessInfo.processInfo.systemUptime
        #endif

        if resolved.initialSurface == nil {
            // This pointer is only a readiness indication. Phase B re-reads the
            // exact tab and its live surface on main before capture or delivery.
            _ = waitForTerminalSurfaceOffMain(resolved.terminalPanel, waitUpTo: 2.0)
        }

        // C11-173: what actually happened, for an honest response. `submitted`
        // is the effective submit (a trailing newline in the payload means Enter
        // even when `submit` is false, unless preserve_newlines keeps it as
        // content); `queued` means the surface had no PTY, so
        // nothing has reached the target yet and the payload flushes on attach.
        nonisolated(unsafe) var queued = false
        nonisolated(unsafe) var submitted = false
        let delivery = SendTextDelivery(text, submit: submit, preserveNewlines: preserveNewlines)
        let wantsReturn = delivery.wantsReturn
        let waitsForBareReturnOutcome = wantsReturn && delivery.body.isEmpty
        let allowUnguarded = v2Bool(params, "allow_unguarded") ?? false
        nonisolated(unsafe) var phaseBFields: [String: Any] = [:]
        nonisolated(unsafe) var phaseBError: V2CallResult?
        let phaseBSema = DispatchSemaphore(value: 0)
        Task { @MainActor in
            var submissionCompletesPhaseB = false
            defer {
                if !submissionCompletesPhaseB { phaseBSema.signal() }
            }
            let targetIsCurrent = SendInputGuard.targetIsCurrent(
                expectedWorkspace: resolved.workspace,
                currentWorkspaces: resolved.workspaceManager.workspaces,
                expectedPanel: resolved.terminalPanel,
                currentPanel: resolved.workspace.terminalPanel(for: resolved.panelId)
            )
            let liveSurface = targetIsCurrent ? resolved.terminalPanel.surface.surface : nil
            let observation: PromptInputObservation
            var promptIsMissing = false
            if !targetIsCurrent {
                observation = .unavailable
            } else if let liveSurface,
                      case let harness = resolved.workspace.surfaceActivityTerminalKind(panelId: resolved.panelId),
                      let region = capturePromptInputRegion(surface: liveSurface, harness: harness) {
                observation = .activeScreen(region, harness: harness)
                // This path reads the screen once.
                promptIsMissing = SendInputGuard.missingPrompt(
                    state: observation.classification.state, harness: harness, allowUnguarded: allowUnguarded, looks: .max,
                    consoleIsOff: dshConsoleIsOff(resolved)) == .refuse
            } else {
                // A cold live exact tab and a busy/unavailable capture preserve
                // today's queue/delivery behavior, with the uncertainty exposed.
                observation = .unknown
            }

            let decision = SendInputGuard.perform(
                state: observation.classification.state,
                promptRowShown: observation.classification.promptRowShown || promptIsMissing,
                allowUnguarded: allowUnguarded,
                targetAvailable: targetIsCurrent
            ) {
                if let liveSurface {
                    if waitsForBareReturnOutcome {
                        submissionCompletesPhaseB = true
                        _ = deliverSocketSendText(
                            text,
                            submit: submit,
                            preserveNewlines: preserveNewlines,
                            terminalSurface: resolved.terminalPanel.surface,
                            surface: liveSurface,
                            onReturnDispatched: { didDispatch in
                                submitted = didDispatch
                                resolved.terminalPanel.surface.forceRefresh(reason: "terminalController.v2SurfaceSendText")
                                phaseBSema.signal()
                            }
                        )
                    } else {
                        submitted = deliverSocketSendText(
                            text,
                            submit: submit,
                            preserveNewlines: preserveNewlines,
                            terminalSurface: resolved.terminalPanel.surface,
                            surface: liveSurface
                        )
                        resolved.terminalPanel.surface.forceRefresh(reason: "terminalController.v2SurfaceSendText")
                    }
                } else {
                    // Use the same submit helper as attached delivery so a
                    // queued Return is dispatched after the bracketed paste.
                    resolved.terminalPanel.surface.sendQueuedSocketText(
                        text, submit: submit, preserveNewlines: preserveNewlines
                    )
                    submitted = wantsReturn
                    queued = true
                }
            }

            switch decision {
            case .unavailable:
                var data = observation.responseFields
                data["reason"] = "target_unavailable"
                phaseBError = .err(
                    code: "not_found",
                    message: String(localized: "socket.send.target_unavailable", defaultValue: "Target panel is no longer available."),
                    data: data
                )
            case .refuse(let reason):
                var data = observation.responseFields
                data["input_guard"] = SendInputGuardStatus.refused.rawValue
                data["reason"] = reason
                phaseBError = .err(
                    code: "input_guard_refused",
                    message: String(format: String(
                        localized: "socket.send.guard_refused",
                        defaultValue: "Input guard refused the send because a %@ is present. Nothing was sent; do not press Enter. If the operator is mid-draft, raise a flag (c11 raise-flag) instead of retrying."
                    ), reason),
                    data: data
                )
            case .deliver(let status):
                phaseBFields = observation.responseFields
                phaseBFields["input_guard"] = status.rawValue
            }
        }
        if phaseBSema.wait(timeout: .now() + 5) == .timedOut {
            submitted = false
        }
        if let phaseBError { return phaseBError }

        #if DEBUG
        let sendMs = (ProcessInfo.processInfo.systemUptime - sendStart) * 1000.0
        dlog(
            "socket.surface.send_text workspace=\(resolved.workspaceIdString.prefix(8)) surface=\(resolved.panelIdString.prefix(8)) queued=\(queued ? 1 : 0) chars=\(text.count) ms=\(String(format: "%.2f", sendMs))"
        )
        #endif

        var envelope = resolved.responseEnvelope
        envelope["submitted"] = submitted
        envelope["queued"] = queued
        envelope["delivered"] = !queued
        for (key, value) in phaseBFields { envelope[key] = value }
        EventEmitter.shared.emitPanelInputSent(
            workspace: resolved.workspaceId,
            surface: resolved.panelId,
            callerPanelId: resolved.callerPanelId,
            callerTitle: resolved.callerTitle,
            targetTitle: resolved.targetTitle,
            kind: "text",
            text: text,
            submitted: submitted,
            queued: queued
        )
        return .ok(envelope)
    }

    /// Whether c11's dsh plugin said it draws no prompt in this panel. Silence is not "off".
    @MainActor
    private func dshConsoleIsOff(_ resolved: PanelSendPhaseAResolved) -> Bool {
        PanelMetadataStore.shared.getMetadata(workspaceId: resolved.workspaceId, surfaceId: resolved.panelId)
            .metadata[MetadataKey.dshConsole] as? String == "off"
    }

    @MainActor
    private func hcSocketGuardAllows(_ receipt: HCScreenReceipt, terminal: TerminalSurface,
                                     allowUnguarded: Bool, wantsReturn: Bool, bodyIsEmpty: Bool, localCommand: Bool,
                                     resolved: PanelSendPhaseAResolved,
                                     result: HCSocketSendResult) -> Bool {
        guard terminal.hcSession?.currentDisplayRevision == receipt.revision else { return false }
        guard SendInputGuard.targetIsCurrent(expectedWorkspace: resolved.workspace,
                currentWorkspaces: resolved.workspaceManager.workspaces, expectedPanel: resolved.terminalPanel,
                currentPanel: resolved.workspace.terminalPanel(for: resolved.panelId)) else { return false }
        // C11-713: a doorbell line is out with its Return still to come. The agent may not have drawn the
        // line yet, so the composer can read as empty; text typed now would be joined to that line.
        guard !MailboxDoorbellRing.isOpen(resolved.panelId) else { result.setDoorbellOpen(); return false }
        guard let native = terminal.surface else { return false }
        let harness: String? = resolved.workspace.surfaceActivityTerminalKind(panelId: resolved.panelId)
        guard let region = capturePromptInputRegion(surface: native, harness: harness) else { return false }
        let observation = PromptInputObservation.activeScreen(region, harness: harness)
        switch SendInputGuard.missingPrompt(
            state: observation.classification.state, harness: harness, allowUnguarded: allowUnguarded, looks: result.looks,
            consoleIsOff: dshConsoleIsOff(resolved)) {
        case .deliver: break
        case .lookAgain: result.noteLook(); return false
        case .refuse: return false
        }
        if case .deliver(let status) = SendInputGuard.decide(
            state: observation.classification.state, promptRowShown: observation.classification.promptRowShown,
            allowUnguarded: allowUnguarded) {
            result.setGuardStatus(status.rawValue)
            // C11H-298: the screen just read is the baseline the Return is judged against.
            var baseline = sendConfirmationFacts(panelID: resolved.panelId, record: terminal.hcLiveRecord)
            baseline.prompt = observation.classification.state
            baseline.frame = SendSubmitConfirmation.frame(of: region)
            // Waiting needs a composer c11 can read; `agentOwned` (what JSON `submitted` means) needs only an agent.
            let canReadComposer = PromptInputClassifier.supportsComposer(harness: harness)
            let expectation = SendSubmitConfirmation.expectation(wantsReturn: wantsReturn, bodyIsEmpty: bodyIsEmpty,
                screen: true, isAgent: canReadComposer, unguarded: allowUnguarded, baseline: baseline,
                localCommand: localCommand)
            result.setConfirmation(expectation, baseline: baseline, harness: harness,
                agentOwned: canReadComposer
                    || SendSubmitConfirmation.screenTargetIsAgent(harness: harness, record: terminal.hcLiveRecord))
            return true
        }
        return false
    }

    /// C11H-298: hc's record and the live journal for one panel, read on main. The journal is lock-guarded.
    @MainActor
    private func sendConfirmationFacts(panelID: UUID, record: HCTerminalRecord?) -> SendSubmitConfirmation.Facts {
        let journal = JournalCoordinator.shared.snapshot(panelID: panelID).flatMap { $0.isHistorical ? nil : $0 }
        return SendSubmitConfirmation.Facts(hcStatus: record?.status, hcStatusMs: record?.statusTimestampMilliseconds,
            hcTurn: record?.turn, journalPhase: journal?.phase, journalSinceMs: journal?.sinceMs,
            journalTurnID: journal?.turnID)
    }

    /// C11H-298: after a send's Return, wait (bounded, on this socket worker) for the agent's own evidence that it
    /// took the line. Each look is one short main hop: hc's record, the journal, and the prompt when the panel has
    /// a screen.
    nonisolated private func awaitSendSubmitConfirmation(baseline: SendSubmitConfirmation.Facts, harness: String?,
                                                        resolved: PanelSendPhaseAResolved,
                                                        deadline: Date) -> SendSubmitConfirmation.Verdict {
        SendSubmitConfirmation.wait(baseline: baseline, deadline: deadline) { timeout in
            // A busy main thread gives no answer for this look, and never holds the send past its deadline; a look
            // it never reached in time is dropped rather than run late (C11H-305).
            SendSubmitConfirmation.timedLook(timeout: timeout,
                                             schedule: { work in Task { @MainActor in work() } }) {
                MainActor.assumeIsolated {
                    let terminal = resolved.terminalPanel.surface
                    var now = self.sendConfirmationFacts(panelID: resolved.panelId, record: terminal.hcLiveRecord)
                    if let native = terminal.surface,
                       let region = self.capturePromptInputRegion(surface: native, harness: harness) {
                        now.prompt = PromptInputObservation.activeScreen(region, harness: harness).classification.state
                        now.frame = SendSubmitConfirmation.frame(of: region)
                    }
                    return now
                }
            }
        }
    }

    @MainActor
    private func hcSocketSend(delivery: SendTextDelivery, allowUnguarded: Bool, deadline: Date,
                              resolved: PanelSendPhaseAResolved, result: HCSocketSendResult) async {
        guard SendInputGuard.targetIsCurrent(expectedWorkspace: resolved.workspace,
            currentWorkspaces: resolved.workspaceManager.workspaces, expectedPanel: resolved.terminalPanel,
            currentPanel: resolved.workspace.terminalPanel(for: resolved.panelId)) else {
            result.set(.refused(.staleIdentity)); return
        }
        let terminal = resolved.terminalPanel.surface
        if HCHeadless.sendRoute(hasSurface: terminal.surface != nil, hasHeadlessBridge: terminal.hcHeadlessBridge != nil) == .statusDecision {
            // C11H-112: a terminal running headless has no screen, so its hc status decides (see
            // `HCHeadless.sendDecision`): idle/done/working agents and plain shells deliver; a blocked agent or one
            // with no current status refuses unless `--allow-unguarded`. Every refusal writes one diagnostics line.
            let record = terminal.hcLiveRecord
            switch HCHeadless.sendDecision(record: record, allowUnguarded: allowUnguarded,
                                           doorbellInFlight: FeedAnswerInFlight.isActive(panelID: resolved.panelId)) {
            case .busy:
                result.set(.refused(.queueFull))
            case .refuse(let status):
                HCDiagnosticRecorder.shared.recordHeadlessSendRefused(panelID: resolved.panelId,
                    terminal: record?.key.localAddress, status: status, callerPanelID: resolved.callerPanelId)
                result.setRefusalDetail(status)
                result.set(.refused(.guardRefused))
            case .deliver:
                var guardStatus = allowUnguarded ? "unguarded_headless" : "headless_status"
                // C11-724: hc's status cannot see text left in the composer (a draft typed before a relaunch,
                // in a panel restored with no screen); the send would be spliced onto it and submitted. Read
                // the composer from hc's paint first, as the mailbox doorbell does.
                let harness: String? = resolved.workspace.surfaceActivityTerminalKind(panelId: resolved.panelId)
                var waitSeconds = HCInputReadyQueue.socketWaitSeconds
                if HCHeadless.sendReadsComposer(record: record, allowUnguarded: allowUnguarded,
                        harnessHasReader: PromptInputClassifier.supportsComposer(harness: harness)) {
                    result.setOnlyReading(true)
                    let decision = await resolved.workspace.headlessSendComposerDecision(surfaceId: resolved.panelId)
                    // The reads suspended. Before any byte: still this panel, still with no screen, and hc's
                    // word and the doorbell's mark as the first decision found them. Anything else is busy
                    // (nothing written; a send again takes the route the panel has by then).
                    guard !Task.isCancelled,
                          SendInputGuard.targetIsCurrent(expectedWorkspace: resolved.workspace,
                              currentWorkspaces: resolved.workspaceManager.workspaces, expectedPanel: resolved.terminalPanel,
                              currentPanel: resolved.workspace.terminalPanel(for: resolved.panelId)),
                          HCHeadless.sendRoute(hasSurface: terminal.surface != nil,
                                               hasHeadlessBridge: terminal.hcHeadlessBridge != nil) == .statusDecision,
                          HCHeadless.sendDecision(record: terminal.hcLiveRecord, allowUnguarded: false,
                              doorbellInFlight: FeedAnswerInFlight.isActive(panelID: resolved.panelId)) == .deliver else {
                        result.set(.refused(.queueFull))
                        return
                    }
                    switch decision {
                    case .deliver(let status):
                        guardStatus = status
                    case .refuse(let reason):
                        HCDiagnosticRecorder.shared.recordHeadlessSendRefused(panelID: resolved.panelId,
                            terminal: record?.key.localAddress, status: reason, callerPanelID: resolved.callerPanelId)
                        result.setComposerRefusal(reason)
                        result.set(.refused(.guardRefused))
                        return
                    case .readAgain:
                        result.set(.refused(.queueFull))
                        return
                    }
                    // The reads used part of this send's time. The write waits for its turn only as long as
                    // leaves it room to finish before the send gives up; with too little left, nothing is
                    // written and the send is busy, safe to send again.
                    guard let wait = HCHeadless.sendWriteWaitSeconds(remaining: deadline.timeIntervalSinceNow) else {
                        result.set(.refused(.queueFull))
                        return
                    }
                    waitSeconds = wait
                    result.setOnlyReading(false)
                }
                result.setGuardStatus(guardStatus)
                // C11H-298: with no screen, only the agent's turn can confirm its Return. hc's record as it
                // stands now: the reads above may have taken a moment.
                let current = terminal.hcLiveRecord
                let baseline = sendConfirmationFacts(panelID: resolved.panelId, record: current)
                let isAgent = HCHeadless.sendTargetsAgent(current)
                let expectation = SendSubmitConfirmation.expectation(wantsReturn: delivery.wantsReturn,
                    bodyIsEmpty: delivery.body.isEmpty, screen: false, isAgent: isAgent,
                    unguarded: allowUnguarded, baseline: baseline,
                    localCommand: SendSubmitConfirmation.isLocalCommand(delivery.body, harness: harness))
                result.setConfirmation(expectation, baseline: baseline, harness: nil, agentOwned: isAgent)
                let outcome = await terminal.submitHCInput(delivery.body, submit: delivery.wantsReturn, source: .socket,
                    screenGuard: nil, waitSeconds: waitSeconds)
                terminal.noteHCSocketSend(body: delivery.body, wantsReturn: delivery.wantsReturn, outcome: outcome)
                result.set(outcome)
            }
            return
        }
        // C11-713: busy while a doorbell line is out and unsettled, before this send takes a place in line
        // (the check before any byte asks again).
        guard !MailboxDoorbellRing.isOpen(resolved.panelId) else { result.set(.refused(.queueFull)); return }
        let localCommand = SendSubmitConfirmation.isLocalCommand(delivery.body,
            harness: resolved.workspace.surfaceActivityTerminalKind(panelId: resolved.panelId))
        let screenGuard: HCInputGuard = { [self] receipt in
            hcSocketGuardAllows(receipt, terminal: terminal, allowUnguarded: allowUnguarded,
                                wantsReturn: delivery.wantsReturn, bodyIsEmpty: delivery.body.isEmpty,
                                localCommand: localCommand,
                                resolved: resolved, result: result)
        }
        var outcome: HCInputOutcome = await terminal.submitHCInput(delivery.body, submit: delivery.wantsReturn,
            source: .socket, screenGuard: screenGuard, waitSeconds: HCInputReadyQueue.socketWaitSeconds)
        var looks = 0
        while result.looks > looks, case .refused(.guardRefused) = outcome, !Task.isCancelled {
            looks = result.looks
            try? await Task.sleep(nanoseconds: 60_000_000)
            outcome = await terminal.submitHCInput(delivery.body, submit: delivery.wantsReturn,
                source: .socket, screenGuard: screenGuard, waitSeconds: HCInputReadyQueue.socketWaitSeconds)
        }
        if result.refusedForDoorbell, case .refused(.guardRefused) = outcome { outcome = .refused(.queueFull) }
        terminal.noteHCSocketSend(body: delivery.body, wantsReturn: delivery.wantsReturn, outcome: outcome)
        result.set(outcome)
    }

    /// Only the socket worker waits. The main-actor task suspends through
    /// parsing/writer completion; its exact port is never retargeted on retry.
    nonisolated private func v2SendHCText(_ text: String, submit: Bool, preserveNewlines: Bool,
                                         allowUnguarded: Bool, resolved: PanelSendPhaseAResolved,
                                         started: Date) -> V2CallResult {
        let result = HCSocketSendResult()
        let done = DispatchSemaphore(value: 0)
        let delivery = SendTextDelivery(text, submit: submit, preserveNewlines: preserveNewlines)
        let deadline = Date().addingTimeInterval(hcSendDeadlineSeconds)
        let task = Task<Void, Never> { @MainActor in
            defer { done.signal() }
            await self.hcSocketSend(delivery: delivery, allowUnguarded: allowUnguarded, deadline: deadline,
                                    resolved: resolved, result: result)
        }
        if done.wait(timeout: .now() + hcSendDeadlineSeconds) == .timedOut {
            task.cancel()
            // The cancellation handler revokes the writer reservation. Wait
            // for its actual receipt, including any body prefix already sent.
            _ = done.wait(timeout: .now() + 2)
        }
        // C11-724: out of time while still reading the composer of a panel with no screen, no write was asked
        // for and the cancelled send asks for none: that is busy, not an interrupted write.
        let (settled, guardStatus) = result.readSettled()
        guard let outcome = settled else {
            return .err(code: "hc_input_unconfirmed", message: String(localized: "hc.input.interrupted",
                defaultValue: "Input interrupted. Some input may have arrived. Previous input will not be sent again."),
                data: ["retry_safe": false, "submitted": false, "delivered": false])
        }
        switch outcome {
        case .refused(let reason):
            var refusal: [String: Any] = ["outcome": "refused", "body_bytes_written": 0, "return_written": false,
                                          "submitted": false, "delivered": false, "queued": false]
            var message = HCInputNotice.refused(reason).agentMessage(panelRef: resolved.panelIdString)
            if let detail = result.refusalDetail {
                // C11H-112: no screen to guard, and hc's status says why this send was refused.
                refusal["headless_status"] = detail
                message += " " + String(format: String(localized: "hc.headless.sendRefused",
                    defaultValue: "(terminal has no screen; hc status: %@. Use --allow-unguarded to send anyway.)"), detail)
            }
            if let composer = result.composerRefusal {
                // C11-724: the composer check of a terminal with no screen. Nothing was written.
                refusal["headless_composer"] = composer
                refusal["reason"] = composer
                refusal["retry_safe"] = true
                message += " " + Self.headlessComposerRefusalMessage(reason: composer)
            }
            return .err(code: "hc_input_" + reason.rawValue, message: message, data: refusal)
        case .uncertain(let receipt):
            return .err(code: "hc_input_uncertain", message: HCInputNotice.interrupted(receipt).agentMessage(panelRef: resolved.panelIdString),
                data: ["outcome": "uncertain", "operation_id": receipt.operationID.uuidString,
                       "body_bytes_written": receipt.bodyBytesWritten, "return_written": receipt.returnWritten,
                       "submitted": receipt.returnWritten, "delivered": false, "queued": false, "retry_safe": false])
        case .written(let receipt):
            // C11H-298: a written Return is bytes, not a taken line. Wait for the agent's turn when one is due,
            // inside the CLI's 10 s deadline (`started` is the command's own start, before target resolution).
            let (expectation, baseline, harness) = result.readConfirmation()
            var verdict: SendSubmitConfirmation.Verdict?
            if receipt.returnWritten, expectation == .turnStart, let baseline {
                let deadline = min(Date().addingTimeInterval(SendSubmitConfirmation.waitSeconds),
                                   started.addingTimeInterval(8))
                verdict = awaitSendSubmitConfirmation(baseline: baseline, harness: harness,
                                                      resolved: resolved, deadline: deadline)
            }
            // For an agent, `submitted` is the agent's confirmed take and nothing else (a line it was not waited
            // on, mid-turn or a slash command, is `submitted: false` with `return_written: true`). For any other
            // program it stays "Return written".
            let submitted = SendSubmitConfirmation.submittedField(verdict: verdict, agentOwned: result.targetIsAgent,
                                                                  returnWritten: receipt.returnWritten)
            EventEmitter.shared.emitPanelInputSent(workspace: resolved.workspaceId, surface: resolved.panelId,
                callerPanelId: resolved.callerPanelId, callerTitle: resolved.callerTitle,
                targetTitle: resolved.targetTitle, kind: "text", text: text,
                submitted: submitted, queued: false)
            if case .unconfirmed(let reason)? = verdict {
                // The target's identity rides along: this is the path where the caller must go and read the panel.
                var data = resolved.responseEnvelope
                data.merge(["outcome": "written", "operation_id": receipt.operationID.uuidString,
                            "body_bytes_written": receipt.bodyBytesWritten, "return_written": true,
                            "submitted": false, "delivered": true, "queued": false, "confirmed": false,
                            "submit_check": "unconfirmed", "unconfirmed_reason": reason,
                            "input_guard": guardStatus, "retry_safe": false]) { _, new in new }
                return .err(code: "send_unconfirmed",
                    message: Self.sendUnconfirmedMessage(reason: reason, panelRef: resolved.panelIdString), data: data)
            }
            var envelope = resolved.responseEnvelope
            envelope["outcome"] = "written"
            envelope["operation_id"] = receipt.operationID.uuidString
            envelope["body_bytes_written"] = receipt.bodyBytesWritten
            envelope["return_written"] = receipt.returnWritten
            envelope["submitted"] = submitted
            envelope["delivered"] = true
            envelope["queued"] = false
            envelope["input_guard"] = guardStatus
            switch verdict {
            case .confirmed(let evidence)?:
                envelope["confirmed"] = true
                envelope["submit_check"] = "confirmed"
                envelope["submit_evidence"] = evidence
            default:
                envelope["confirmed"] = false
                envelope["submit_check"] = "not_applicable"
                if case .none(let why)? = expectation { envelope["submit_check_reason"] = why }
            }
            return .ok(envelope)
        }
    }

    /// C11-724: why a send to a terminal with no screen was refused by its composer check. Each says that
    /// nothing was sent, that sending again is safe, and how to override.
    nonisolated static func headlessComposerRefusalMessage(reason: String) -> String {
        switch reason {
        case "draft":
            return String(localized: "hc.headless.sendRefused.draft",
                defaultValue: "(terminal has no screen, and its composer holds text someone left there. Nothing was sent, so sending again is safe once that text is gone. Use --allow-unguarded to send anyway; the send is then added to that text and submitted with it.)")
        case "dialog":
            return String(localized: "hc.headless.sendRefused.dialog",
                defaultValue: "(terminal has no screen, and its agent is showing a dialog or chooser. Nothing was sent, so sending again is safe once it is answered. Use --allow-unguarded to send anyway.)")
        default:
            return String(localized: "hc.headless.sendRefused.composerUnread",
                defaultValue: "(terminal has no screen, and c11 could not read its composer, so it cannot tell that no text was left there. Nothing was sent, so sending again is safe. Use --allow-unguarded to send anyway.)")
        }
    }

    /// C11H-298: the error for a Return that was written but not taken.
    nonisolated static func sendUnconfirmedMessage(reason: String, panelRef: String) -> String {
        let why: String
        switch reason {
        case "composer_holds_text":
            why = String(localized: "socket.send.unconfirmed.composer", defaultValue: "the text is still in its composer")
        case "dialog":
            why = String(localized: "socket.send.unconfirmed.dialog", defaultValue: "a dialog or chooser is showing")
        default:
            why = String(localized: "socket.send.unconfirmed.no_turn", defaultValue: "its turn did not start")
        }
        return String(format: String(localized: "socket.send.unconfirmed",
            defaultValue: "Not submitted: the text was typed and Return was pressed in %@, but the agent did not take it (%@). Do not send the text again. Read the panel first; if the text is still in its composer, submit it with c11 send-key --panel %@ enter."),
            panelRef, why, panelRef)
    }

    // C11-26: surface.send_key matches surface.send_text's deadlock shape
    // (v2MainSync wrap → waitForTerminalSurface → v2AwaitCallback nesting
    // CFRunLoopRun on a held main queue). Migrate it to the same Phase A /
    // Phase B pattern. See `v2SurfaceSendText` for the full rationale.
    nonisolated func v2PanelSendKey(params: [String: Any]) -> V2CallResult {
        guard let key = v2String(params, "key") else {
            return .err(code: "invalid_params", message: "Missing key", data: nil)
        }

        let phaseASema = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var phaseAOutcome: PanelSendPhaseAOutcome = .err(.err(code: "internal_error", message: "Failed to send key", data: nil))
        Task { @MainActor in
            defer { phaseASema.signal() }
            phaseAOutcome = resolveSurfaceSendTargets(params: params)
        }
        phaseASema.wait()

        let resolved: PanelSendPhaseAResolved
        switch phaseAOutcome {
        case .err(let err):
            return err
        case .ok(let r):
            resolved = r
        }

        // C11H-112: a terminal running headless has no Ghostty surface; its keys go through hc as bytes.
        if resolved.initialSurface == nil, let keyText = HCHeadless.keyText(forNamedKey: key) {
            let headlessSema = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var headlessOutcome: HCInputOutcome?
            let headlessTask = Task { @MainActor in
                defer { headlessSema.signal() }
                let terminal = resolved.terminalPanel.surface
                guard terminal.surface == nil, terminal.hcHeadlessBridge != nil else { return }
                let outcome = await terminal.submitHCInput(keyText, submit: false, source: .socket,
                    waitSeconds: HCInputReadyQueue.socketWaitSeconds)
                // C11H-203: as on the PTY path (`socketKeyTextIsDraft`), only a
                // key that types text (space) leaves a draft; Escape, Ctrl and
                // arrows do not.
                if keyText == " " { terminal.noteHCSocketSend(body: keyText, wantsReturn: false, outcome: outcome) }
                headlessOutcome = outcome
            }
            if headlessSema.wait(timeout: .now() + 5) == .timedOut { headlessTask.cancel(); _ = headlessSema.wait(timeout: .now() + 2) }
            if let outcome = headlessOutcome {
                switch outcome {
                case .written:
                    EventEmitter.shared.emitPanelInputSent(workspace: resolved.workspaceId, surface: resolved.panelId,
                        callerPanelId: resolved.callerPanelId, callerTitle: resolved.callerTitle,
                        targetTitle: resolved.targetTitle, kind: "key", text: key,
                        submitted: TerminalController.namedKeySubmits(key))
                    return .ok(resolved.responseEnvelope)
                case .refused(let reason):
                    return .err(code: "hc_input_" + reason.rawValue, message: HCInputNotice.refused(reason).agentMessage(panelRef: resolved.panelIdString),
                                data: ["outcome": "refused", "delivered": false])
                case .uncertain(let receipt):
                    return .err(code: "hc_input_uncertain", message: HCInputNotice.interrupted(receipt).agentMessage(panelRef: resolved.panelIdString),
                                data: ["outcome": "uncertain", "delivered": false, "retry_safe": false])
                }
            }
        }

        let resolvedSurface: ghostty_surface_t?
        if let initialSurface = resolved.initialSurface {
            resolvedSurface = initialSurface
        } else {
            resolvedSurface = waitForTerminalSurfaceOffMain(resolved.terminalPanel, waitUpTo: 2.0)
        }
        guard resolvedSurface != nil else {
            return .err(code: "internal_error", message: "Panel not ready", data: ["surface_id": resolved.panelIdString])
        }

        enum PhaseBOutcome {
            case ok
            case unknownKey
            case surfaceNotReady
            /// Refused with nothing sent: the panel's input is paused, or a mail line is being typed into it.
            case inputPaused(V2CallResult)
        }
        let phaseBSema = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var phaseBOutcome: PhaseBOutcome = .surfaceNotReady
        Task { @MainActor in
            defer { phaseBSema.signal() }
            // C11-26 review B2: revalidate the live surface pointer on
            // @MainActor before sendNamedKey. See v2SurfaceSendText for the
            // teardown-between-phases rationale.
            guard resolved.terminalPanel.surface.surface != nil else {
                phaseBOutcome = .surfaceNotReady
                return
            }
            guard TerminalController.namedKeyEvent(for: key) != nil else {
                phaseBOutcome = .unknownKey
                return
            }
            // An input transaction like every programmatic writer: a key sent
            // while another writer's paste-then-Return is in flight waits for
            // it instead of landing inside it.
            let terminalSurface = resolved.terminalPanel.surface
            // C11-713: a mail doorbell's line is out in this panel with its Return still to come. A key now
            // would edit that line or be submitted with it: busy, nothing sent, safe to send again.
            if MailboxDoorbellRing.isOpen(resolved.panelId) {
                phaseBOutcome = .inputPaused(.err(code: "hc_input_" + HCInputRefusal.queueFull.rawValue,
                    message: HCInputNotice.refused(.queueFull).agentMessage(panelRef: resolved.panelIdString),
                    data: ["outcome": "refused", "delivered": false, "retry_safe": true]))
                return
            }
            // C11H-124: a paused panel drops keys inside the input coordinator, so the
            // key would be reported sent and do nothing. Say it is paused instead.
            if let refusal = HCPausedInputGate.keyRefusal(policy: terminalSurface.hcSession?.disconnectedInput,
                                                          panelRef: resolved.panelIdString) {
                phaseBOutcome = .inputPaused(refusal)
                return
            }
            terminalSurface.performInputTransaction { [weak self, weak terminalSurface] finish in
                defer { finish() }
                guard let self, let terminalSurface, let liveSurface = terminalSurface.surface else { return }
                _ = self.sendNamedKey(liveSurface, keyName: key, stillLive: { [weak terminalSurface] in terminalSurface?.surface })
                terminalSurface.forceRefresh(reason: "terminalController.v2SurfaceSendKey")
            }
            phaseBOutcome = .ok
        }
        phaseBSema.wait()

        switch phaseBOutcome {
        case .ok:
            EventEmitter.shared.emitPanelInputSent(
                workspace: resolved.workspaceId,
                surface: resolved.panelId,
                callerPanelId: resolved.callerPanelId,
                callerTitle: resolved.callerTitle,
                targetTitle: resolved.targetTitle,
                kind: "key",
                text: key,
                submitted: TerminalController.namedKeySubmits(key)
            )
            return .ok(resolved.responseEnvelope)
        case .unknownKey:
            return .err(code: "invalid_params", message: "Unknown key", data: ["key": key])
        case .surfaceNotReady:
            return .err(code: "internal_error", message: "Panel not ready", data: ["surface_id": resolved.panelIdString])
        case .inputPaused(let refusal):
            return refusal
        }
    }

    /// C11H-124: `c11 retry-input --panel <ref>`. Clears a panel's input pause the way
    /// the Retry input button does, so an agent can recover a stuck panel; it never
    /// resends the interrupted input. Waits briefly for the fresh attachment the
    /// pause asks for.
    nonisolated func v2PanelRetryInput(params: [String: Any]) -> V2CallResult {
        guard let panelRef = params["surface_id"] as? String,
              !panelRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .err(code: "invalid_params", message: String(localized: "socket.input_state.tab_required", defaultValue: "A panel identifier is required."), data: nil)
        }
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: V2CallResult = .err(code: "internal_error", message: "Failed to retry input", data: nil)
        let task = Task { @MainActor in
            defer { done.signal() }
            v2RefreshKnownRefs()
            if let rejection = v2RejectUnresolvedTargetRefs(params) { result = rejection; return }
            switch resolveSurfaceSendTargets(params: params) {
            case .err(let error):
                result = error
            case .ok(let resolved):
                guard let policy = resolved.terminalPanel.surface.hcSession?.disconnectedInput else {
                    result = .err(code: "not_supported", message: String(localized: "socket.retry_input.unsupported",
                        defaultValue: "This panel has no held input to retry."), data: nil)
                    return
                }
                let outcome = await policy.retryInputWaiting(seconds: 3)
                result = HCPausedInputGate.retryReply(outcome, refusal: policy.retryFailure,
                                                      envelope: resolved.responseEnvelope)
            }
        }
        if done.wait(timeout: .now() + 8) == .timedOut {
            task.cancel()
            return .err(code: "timeout", message: String(localized: "socket.retry_input.timeout", defaultValue: "Retry input timed out."), data: nil)
        }
        return result
    }

    // C11-26: surface.clear_history doesn't have the deadlock vector (no
    // waitForTerminalSurface inside its body), but is migrated to the
    // socketWorker policy for uniformity with the rest of the surface.* family.
    // Single-phase: one Task @MainActor + DispatchSemaphore wraps the whole
    // body, no Phase B waiting.
    nonisolated func v2PanelClearHistory(params: [String: Any]) -> V2CallResult {
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: V2CallResult = .err(code: "internal_error", message: "Failed to clear history", data: nil)
        Task { @MainActor in
            defer { semaphore.signal() }
            // C11-26: refresh ref handles before resolution; see
            // resolveSurfaceSendTargets for the full rationale.
            v2RefreshKnownRefs()
            if let rejection = v2RejectUnresolvedTargetRefs(params) {
                result = rejection
                return
            }

            guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
                result = .err(code: "unavailable", message: "TabManager not available", data: nil)
                return
            }
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let surfaceId = v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused panel", data: nil)
                return
            }
            guard let terminalPanel = ws.terminalPanel(for: surfaceId) else {
                result = .err(code: "invalid_params", message: "Panel is not a terminal", data: ["surface_id": surfaceId.uuidString])
                return
            }

            guard terminalPanel.performBindingAction("clear_screen") else {
                result = .err(code: "not_supported", message: "clear_screen binding action is unavailable", data: nil)
                return
            }

            terminalPanel.surface.forceRefresh(reason: "terminalController.v2SurfaceClearHistory")
            let windowId = v2ResolveWindowId(workspaceManager: workspaceManager)
            var payload: [String: Any] = [
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId)
            ]
            // C11H-24 / X.4: hc 0.1.16 has no primitive to clear its own
            // history, so an hc terminal's clear is local and says so.
            payload.merge(HCClearHistoryResult.fields(isHCTerminal: terminalPanel.hcEndIdentity != nil)) { _, new in new }
            result = .ok(payload)
        }
        semaphore.wait()
        return result
    }

    /// Surface teardown is serialized on main, so try-lock and bounded native
    /// copying stay in one main turn. Caller-owned buffers need no native free;
    /// classification runs on this socket worker after the capture completes.
    nonisolated func v2PanelInputState(params: [String: Any]) -> V2CallResult {
        guard CapabilityFeatures.current.supports(.terminalInputState) else {
            return .err(code: "not_supported", message: String(localized: "socket.input_state.unsupported", defaultValue: "Terminal input-state inspection is unavailable."), data: nil)
        }
        guard let panelRef = params["surface_id"] as? String,
              !panelRef.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .err(code: "invalid_params", message: String(localized: "socket.input_state.tab_required", defaultValue: "A panel identifier is required."), data: nil)
        }

        typealias Capture = (PromptRegionSnapshot?, String?, [String: Any])
        let operation = SelectionReadOperation<Result<Capture, V2CallResult>>()
        Task { @MainActor in
            guard operation.beginCapture() else { return }
            v2RefreshKnownRefs()
            let target: PanelSendPhaseAOutcome
            if let error = v2RejectUnresolvedTargetRefs(params) {
                target = .err(error)
            } else {
                target = resolveSurfaceSendTargets(params: params)
            }
            switch target {
            case .err(let error):
                var data = PromptInputClassification(state: .unavailable, draftLength: nil)
                    .responseFields(source: nil, observedAtMs: nil)
                let code: String
                let message: String
                switch error {
                case .err(let errorCode, let errorMessage, _):
                    code = errorCode
                    message = errorMessage
                case .ok(_):
                    code = "internal_error"
                    message = "Panel target resolution returned success without a resolved target."
                }
                data["target_error"] = code
                operation.complete(.failure(.err(code: code, message: message, data: data)))
            case .ok(let resolved):
                guard SendInputGuard.targetIsCurrent(
                    expectedWorkspace: resolved.workspace,
                    currentWorkspaces: resolved.workspaceManager.workspaces,
                    expectedPanel: resolved.terminalPanel,
                    currentPanel: resolved.workspace.terminalPanel(for: resolved.panelId)
                ) else {
                    let data = PromptInputClassification(state: .unavailable, draftLength: nil)
                        .responseFields(source: nil, observedAtMs: nil)
                    operation.complete(.failure(.err(
                        code: "not_found",
                        message: String(localized: "socket.send.target_unavailable", defaultValue: "Target panel is no longer available."),
                        data: data
                    )))
                    return
                }
                let harness = resolved.workspace.surfaceActivityTerminalKind(panelId: resolved.panelId)
                let snapshot = resolved.terminalPanel.surface.surface.flatMap {
                    capturePromptInputRegion(surface: $0, harness: harness)
                }
                operation.complete(.success((snapshot, harness, resolved.responseEnvelope)))
            }
        }

        guard let result = operation.wait() else {
            return .err(code: "timeout", message: String(localized: "socket.input_state.timeout", defaultValue: "Terminal input-state inspection timed out."), data: nil)
        }
        switch result {
        case .failure(let error):
            return operation.canPublish ? error : .err(
                code: "timeout", message: String(localized: "socket.input_state.timeout", defaultValue: "Terminal input-state inspection timed out."), data: nil
            )
        case .success(let (snapshot, harness, routing)):
            let observation = snapshot.map {
                PromptInputObservation.activeScreen($0, harness: harness)
            } ?? .unavailable
            var payload = routing
            for (key, value) in observation.responseFields { payload[key] = value }
            guard operation.canPublish else {
                return .err(code: "timeout", message: String(localized: "socket.input_state.timeout", defaultValue: "Terminal input-state inspection timed out."), data: nil)
            }
            return .ok(payload)
        }
    }

    /// C11-499: the workspace a panel lives in now, read on the socket worker.
    /// A shell keeps the C11_WORKSPACE_ID it started with, so the CLI asks this
    /// once per command to follow a panel that moved since. `Workspace.panels`
    /// registers every panel's workspace with the journal on add and on a move,
    /// and clears it on close; that lock-guarded map is the answer, so no main hop.
    /// C11H-24: report how explicit closes of these panels ended their hc
    /// sessions, waiting up to `timeout_ms` (default 5000, at most 8000, under
    /// the CLI's 10 s deadline) for the backend's evidence. Socket-worker only:
    /// the wait never runs on main.
    nonisolated func v2PanelEndStatus(params: [String: Any]) -> V2CallResult {
        let raw = (params["surface_ids"] as? [Any]) ?? (params["panel_ids"] as? [Any]) ?? []
        let panelIds = raw.compactMap { ($0 as? String).flatMap(UUID.init(uuidString:)) }
        guard !panelIds.isEmpty, panelIds.count == raw.count else {
            return .err(code: "invalid_params", message: "panel.end_status takes panel_ids: [panel UUID]", data: nil)
        }
        let timeoutMs = min(max((params["timeout_ms"] as? Int) ?? 5000, 0), 8000)
        // Repeated ids are answered once each, in request order.
        let uniqueIds = HCSessionEnd.uniquePanelIds(panelIds)
        let outcomes = HCSessionEnd.waitForOutcomes(panelIds: uniqueIds, timeout: TimeInterval(timeoutMs) / 1000)
        return .ok(["session_end": HCSessionEnd.wireOutcomes(panelIds: uniqueIds, outcomes: outcomes)])
    }

    nonisolated func v2PanelLocate(params: [String: Any]) -> V2CallResult {
        guard let raw = v2String(params, "surface_id") else {
            return .err(code: "missing_ref", message: "panel.locate requires panel_id", data: nil)
        }
        guard let panelId = UUID(uuidString: raw) else {
            return .err(code: "invalid_params", message: "panel.locate takes a panel UUID", data: nil)
        }
        guard let workspaceId = JournalCoordinator.shared.target(panelID: panelId) else {
            return .err(code: "not_found", message: "Panel not found", data: ["panel_id": panelId.uuidString])
        }
        return .ok(["panel_id": panelId.uuidString, "workspace_id": workspaceId.uuidString])
    }

    nonisolated func v2PanelReadSelection(params: [String: Any]) -> V2CallResult {
        guard CapabilityFeatures.current.supports(.terminalSelection) else {
            return .err(code: "not_supported", message: String(localized: "socket.read_selection.unsupported", defaultValue: "Terminal selection reading is unavailable."), data: nil)
        }
        let operation = SelectionReadOperation<TerminalSelectionCapture>()
        let started = DispatchTime.now().uptimeNanoseconds
        Task { @MainActor in
            guard operation.beginCapture() else { return }
            let captureStarted = DispatchTime.now().uptimeNanoseconds
            func fail(_ code: String, _ message: String) {
                operation.complete(.failure(.err(code: code, message: message, data: nil)))
            }
            v2RefreshKnownRefs()
            if let error = v2RejectUnresolvedTargetRefs(params) {
                operation.complete(.failure(error))
                return
            }
            for key in ["window_id", "workspace_id", "surface_id"] where params[key] != nil {
                guard let raw = params[key] as? String, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let uuid = v2UUID(params, key) else {
                    fail("invalid_params", String(format: String(localized: "socket.read_selection.invalid_target", defaultValue: "Invalid or unavailable target: %@."), LegacyWireAliases.displayKey(key)))
                    return
                }
                let live: Bool
                switch key {
                case "window_id": live = AppDelegate.shared?.workspaceManagerFor(windowId: uuid) != nil
                case "workspace_id": live = AppDelegate.shared?.workspaceManagerFor(workspaceId: uuid) != nil
                default: live = AppDelegate.shared?.locateSurface(surfaceId: uuid) != nil
                }
                guard live else {
                    fail("not_found", String(format: String(localized: "socket.read_selection.invalid_target", defaultValue: "Invalid or unavailable target: %@."), LegacyWireAliases.displayKey(key)))
                    return
                }
            }
            guard let manager = v2ResolveWorkspaceManager(params: params),
                  let workspace = v2ResolveWorkspace(params: params, workspaceManager: manager),
                  let panelID = v2UUID(params, "surface_id") ?? workspace.focusedPanelId,
                  let panel = workspace.panels[panelID] else {
                fail("not_found", String(localized: "socket.terminalRead.not_found", defaultValue: "Terminal panel not found."))
                return
            }
            guard let terminal = panel as? TerminalPanel else {
                fail("invalid_params", String(localized: "socket.error.tab_not_terminal", defaultValue: "Panel is not a terminal."))
                return
            }
            // Resolve and fetch the live surface here, not on the worker or in
            // an earlier callback. A queued close/replacement cannot leak a ptr.
            guard manager.workspaces.contains(where: { $0 === workspace }),
                  workspace.terminalPanel(for: panelID) === terminal,
                  let surface = terminal.surface.surface else {
                fail("not_ready", String(localized: "socket.terminalRead.unavailable", defaultValue: "Terminal surface is not ready."))
                return
            }
            let windowID = v2ResolveWindowId(workspaceManager: manager)
            let routing: [String: Any] = [
                "workspace_id": workspace.id.uuidString, "workspace_ref": v2Ref(kind: .workspace, uuid: workspace.id),
                "surface_id": panelID.uuidString, "surface_ref": v2Ref(kind: .surface, uuid: panelID),
                "window_id": v2OrNull(windowID?.uuidString), "window_ref": v2Ref(kind: .window, uuid: windowID)
            ]
            var native = ghostty_text_s()
            let nativeStarted = DispatchTime.now().uptimeNanoseconds
            let status = ghostty_surface_try_read_selection(surface, &native)
            let nativeEnded = DispatchTime.now().uptimeNanoseconds
            var bytes = Data()
            var originalCount = 0
            switch status {
            case GHOSTTY_TEXT_READ_OK:
                // Only OK transfers ownership; every OK exit frees on main,
                // including timeout while native formatting is already running.
                defer { ghostty_surface_free_text(surface, &native) }
                originalCount = Int(native.text_len)
                if originalCount > 0 {
                    guard let pointer = native.text else {
                        fail("internal_error", String(localized: "socket.terminalRead.failed", defaultValue: "Failed to read terminal selection."))
                        return
                    }
                    bytes = Data(bytes: pointer, count: min(originalCount, SelectionRead.byteLimit))
                }
            case GHOSTTY_TEXT_READ_NO_SELECTION:
                break
            case GHOSTTY_TEXT_READ_BUSY:
                fail("busy", String(localized: "socket.terminalRead.busy", defaultValue: "Terminal renderer is busy; retry."))
                return
            default:
                fail("internal_error", String(localized: "socket.terminalRead.failed", defaultValue: "Failed to read terminal selection."))
                return
            }
            let copied = DispatchTime.now().uptimeNanoseconds
            operation.complete(.success(bytes: bytes, originalCount: originalCount,
                hasSelection: status == GHOSTTY_TEXT_READ_OK, routing: routing))
            #if DEBUG
            dlog("selection.read queue_ms=\(Double(captureStarted - started) / 1e6) native_ms=\(Double(nativeEnded - nativeStarted) / 1e6) copy_free_ms=\(Double(copied - nativeEnded) / 1e6) original_bytes=\(originalCount) copied_bytes=\(bytes.count)")
            #endif
        }
        func timeout() -> V2CallResult {
            .err(code: "timeout", message: String(localized: "socket.terminalRead.timeout", defaultValue: "Terminal read timed out."), data: nil)
        }
        guard let capture = operation.wait() else { return timeout() }
        switch capture {
        case .failure(let error): return operation.canPublish ? error : timeout()
        case .success(let bytes, let originalCount, let hasSelection, var routing):
            let encodeStarted = DispatchTime.now().uptimeNanoseconds
            let clipped = SelectionRead.utf8Prefix(bytes, originalCount: originalCount)
            routing["has_selection"] = hasSelection
            routing["kind"] = "terminal"
            routing["text"] = String(decoding: clipped.data, as: UTF8.self)
            routing["base64"] = clipped.data.base64EncodedString()
            routing["truncated"] = clipped.truncated
            #if DEBUG
            dlog("selection.read encode_ms=\(Double(DispatchTime.now().uptimeNanoseconds - encodeStarted) / 1e6) isMain=\(Thread.isMainThread)")
            #endif
            guard operation.canPublish else { return timeout() }
            return .ok(routing)
        }
    }

    // C11-295: one five-second caller deadline covers both main hops and
    // C11-296's existing off-main startup wait. Native formatting after a
    // successful try-lock is still on main and cannot be preempted by timeout.
    nonisolated func v2PanelReadText(params: [String: Any], timeout: TimeInterval = 5.0) -> V2CallResult {
        let deadline = DispatchTime.now() + timeout
        let lineLimit = v2Int(params, "lines")
        if let lineLimit, lineLimit <= 0 {
            return .err(code: "invalid_params", message: "lines must be greater than 0", data: nil)
        }
        let includeScrollback = lineLimit != nil || (v2Bool(params, "scrollback") ?? false)
        typealias Target = (WorkspaceManager, Workspace, TerminalPanel)
        let resolution = TerminalReadCompletion<Result<Target, V2CallResult>>(deadline: deadline)
        Task { @MainActor in
            guard !resolution.isAbandoned else { return }
            v2RefreshKnownRefs()
            if let error = v2RejectUnresolvedTargetRefs(params) {
                resolution.complete(.failure(error))
                return
            }
            guard let manager = v2ResolveWorkspaceManager(params: params) else {
                resolution.complete(.failure(.err(code: "unavailable", message: "TabManager not available", data: nil)))
                return
            }
            guard let workspace = v2ResolveWorkspace(params: params, workspaceManager: manager) else {
                resolution.complete(.failure(.err(code: "not_found", message: "Workspace not found", data: nil)))
                return
            }
            guard let id = v2UUID(params, "surface_id") ?? workspace.focusedPanelId else {
                resolution.complete(.failure(.err(code: "not_found", message: "No focused panel", data: nil)))
                return
            }
            guard let terminal = workspace.terminalPanel(for: id) else {
                resolution.complete(.failure(.err(code: "invalid_params", message: "Panel is not a terminal", data: ["surface_id": id.uuidString])))
                return
            }
            resolution.complete(.success((manager, workspace, terminal)))
        }
        guard let resolved = resolution.wait() else { return Self.terminalReadTimeout() }
        let target: Target
        switch resolved {
        case .failure(let error): return error
        case .success(let value): target = value
        }
        let (manager, workspace, terminal) = target
        let now = DispatchTime.now()
        guard now < deadline else { return Self.terminalReadTimeout() }
        let remaining = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000_000
        // The pointer is a readiness indication only; re-read on main below.
        _ = waitForTerminalSurfaceOffMain(terminal, waitUpTo: min(2.0, remaining))

        typealias Capture = (TerminalReadBytes, [String: Any])
        let capture = TerminalReadCompletion<Result<Capture, V2CallResult>>(deadline: deadline)
        Task { @MainActor in
            guard !capture.isAbandoned else { return }
            let id = terminal.id
            guard manager.workspaces.contains(where: { $0 === workspace }),
                  workspace.terminalPanel(for: id) === terminal,
                  terminal.surface.canAcceptPortalBinding(expectedSurfaceId: id, expectedGeneration: nil) else {
                capture.complete(.failure(.err(code: "not_found", message: "Terminal panel not found", data: ["surface_id": id.uuidString])))
                return
            }
            guard let surface = terminal.surface.surface else {
                if terminal.surface.hcHeadlessBridge != nil {
                    // C11H-112: the terminal runs, with no Ghostty surface to read a screen from yet.
                    capture.complete(.failure(.err(code: "terminal_not_attached", message: String(localized: "hc.headless.readScreen",
                        defaultValue: "Not attached yet: the terminal is running headless, and its screen is readable once a surface attaches."),
                        data: ["headless": true, "surface_id": id.uuidString])))
                    return
                }
                capture.complete(.failure(.err(code: "internal_error", message: "ERROR: Terminal surface not found", data: nil)))
                return
            }
            let native = captureTerminalReadBytes(
                surface: surface, includeScrollback: includeScrollback,
                isAbandoned: { capture.isAbandoned }
            )
            switch native {
            case .failure(let error): capture.complete(.failure(error))
            case .success(let bytes):
                let windowId = v2ResolveWindowId(workspaceManager: manager)
                capture.complete(.success((bytes, [
                    "workspace_id": workspace.id.uuidString,
                    "workspace_ref": v2Ref(kind: .workspace, uuid: workspace.id),
                    "surface_id": id.uuidString,
                    "surface_ref": v2Ref(kind: .surface, uuid: id),
                    "window_id": v2OrNull(windowId?.uuidString),
                    "window_ref": v2Ref(kind: .window, uuid: windowId)
                ])))
            }
        }
        guard let captured = capture.wait() else { return Self.terminalReadTimeout() }
        switch captured {
        case .failure(let error): return error
        case .success(let (bytes, envelope)):
            // Formatting owns only Swift bytes. Keep the socket caller on the
            // same deadline even if a large conversion continues after timeout.
            let formatted = TerminalReadCompletion<V2CallResult>(deadline: deadline)
            DispatchQueue.global(qos: .userInitiated).async {
                autoreleasepool {
                    guard !formatted.isAbandoned else { return }
#if DEBUG
                    let workerStart = ProcessInfo.processInfo.systemUptime
#endif
                    guard let text = bytes.formatted(includeScrollback: includeScrollback, lineLimit: lineLimit) else {
                        formatted.complete(.err(code: "internal_error", message: "ERROR: Failed to read terminal text", data: nil))
                        return
                    }
                    guard !formatted.isAbandoned else { return }
                    var response = envelope
                    response["text"] = text
                    response["base64"] = Data(text.utf8).base64EncodedString()
#if DEBUG
                    dlog("terminal.read.worker bytes=\(text.utf8.count) ms=\((ProcessInfo.processInfo.systemUptime - workerStart) * 1000)")
#endif
                    formatted.complete(.ok(response))
                }
            }
            return formatted.wait() ?? Self.terminalReadTimeout()
        }
    }

    /// Resolve `(Workspace, surfaceId)` for M7 title bar handlers from the generic
    /// `surface_id` / `workspace_id` / focused-surface fallback.
    private func v2ResolveWorkspaceForTitleBar(params: [String: Any]) -> (Workspace, UUID)? {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else { return nil }
        var located: (Workspace, UUID)?
        v2MainSync {
            if let surfaceId = v2UUID(params, "surface_id") {
                if let ws = workspaceManager.workspaces.first(where: { $0.panels[surfaceId] != nil }) {
                    located = (ws, surfaceId)
                    return
                }
                return
            }
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager),
                  let focused = ws.focusedPanelId else { return }
            located = (ws, focused)
        }
        return located
    }

    private func v2PanelGetTitleBarState(params: [String: Any]) -> V2CallResult {
        if let error = v2RejectUnresolvedTargetRefs(
            params, fallbackWorkspaceManager: v2ResolveWorkspaceManager(params: params)
        ) { return error }
        guard let (ws, surfaceId) = v2ResolveWorkspaceForTitleBar(params: params) else {
            return .err(code: "surface_not_found", message: "Panel not found", data: nil)
        }
        var payload: [String: Any] = [:]
        v2MainSync { payload = ws.titleBarStatePayload(panelId: surfaceId) }
        payload["surface_ref"] = v2Ref(kind: .surface, uuid: surfaceId)
        payload["workspace_id"] = ws.id.uuidString
        payload["workspace_ref"] = v2Ref(kind: .workspace, uuid: ws.id)
        return .ok(payload)
    }

    private func v2PanelSetTitleBarVisibility(params: [String: Any]) -> V2CallResult {
        guard let (ws, _) = v2ResolveWorkspaceForTitleBar(params: params) else {
            return .err(code: "surface_not_found", message: "Panel not found", data: nil)
        }
        guard let visible = params["visible"] as? Bool else {
            return .err(code: "invalid_params", message: "visible (bool) required", data: nil)
        }
        v2MainSync { ws.titleBarVisible = visible }
        return .ok(["visible": visible, "workspace_id": ws.id.uuidString])
    }

    private func v2PanelSetTitleBarCollapsed(params: [String: Any]) -> V2CallResult {
        guard let (ws, surfaceId) = v2ResolveWorkspaceForTitleBar(params: params) else {
            return .err(code: "surface_not_found", message: "Panel not found", data: nil)
        }
        guard let collapsed = params["collapsed"] as? Bool else {
            return .err(code: "invalid_params", message: "collapsed (bool) required", data: nil)
        }
        let userInitiated = (params["user"] as? Bool) ?? false
        v2MainSync {
            ws.titleBarCollapsed[surfaceId] = collapsed
            if userInitiated && collapsed {
                ws.titleBarUserCollapsed.insert(surfaceId)
            }
            if !collapsed {
                ws.titleBarUserCollapsed.remove(surfaceId)
            }
        }
        return .ok(["collapsed": collapsed, "surface_id": surfaceId.uuidString])
    }

    /// Resolve the (workspace, surface) target for a surface-addressed command.
    ///
    /// When an explicit `surface_id` is supplied, its owning workspace is found
    /// across ALL workspaces, so a cross-workspace `surface:N` ref resolves even
    /// without `--workspace` — matching how `surface.get_metadata`/`set_metadata`
    /// and the title-bar verbs already resolve (`v2ResolveSurfaceForMetadata`,
    /// `v2ResolveWorkspaceForTitleBar`). Only when no `surface_id` is given do we
    /// fall back to the resolved/focused workspace's focused surface.
    ///
    /// Must be called on the main actor (reads TabManager/Workspace state).
    private func v2ResolveTargetSurface(
        params: [String: Any],
        workspaceManager: WorkspaceManager
    ) -> (workspace: Workspace, surfaceId: UUID)? {
        if let surfaceId = v2UUID(params, "surface_id") {
            guard let owner = workspaceManager.workspaces.first(where: { $0.panels[surfaceId] != nil }) else {
                return nil
            }
            return (owner, surfaceId)
        }
        guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager),
              let focused = ws.focusedPanelId else {
            return nil
        }
        return (ws, focused)
    }

    /// Shared not-found error for the surface-target verbs: distinguishes an
    /// explicit ref we couldn't locate from the no-surface-and-no-focus case.
    private func v2PanelTargetNotFound(params: [String: Any]) -> V2CallResult {
        if let surfaceId = v2UUID(params, "surface_id") {
            return .err(code: "not_found", message: "Panel not found",
                        data: ["surface_id": surfaceId.uuidString])
        }
        return .err(code: "not_found", message: "No focused panel", data: nil)
    }

    private func v2PanelTriggerFlash(params: [String: Any]) -> V2CallResult {
        let requestedAt = FlashRequestTime()
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        // C11-165 COR-1: trigger-flash is a surface-scoped write; an empty or
        // absent ref must not flash the operator-focused surface.
        // v2ResolveTargetSurface reads only surface_id (then falls to focus), so
        // surface_id is the granularity-pinning key — do not accept pane_id.
        if let reject = v2RejectInvalidSurfaceRef(
            params,
            targetKeys: ["surface_id", "workspace_id", "tab_id"],
            requiredAnyOf: ["surface_id"]
        ) {
            return reject
        }

        // CMUX-10: parse + validate the optional color override off-main, before
        // hopping to the main actor. Per CLAUDE.md socket-threading policy.
        let appearance: FlashAppearance
        if let raw = params["color"] as? String {
            guard let color = FlashAppearance.parseHex(raw) else {
                return .err(
                    code: "invalid_argument",
                    message: "--color must be a hex value like #F5C518.",
                    data: ["color": raw]
                )
            }
            appearance = FlashAppearance(color: color, envelope: .paneRing)
        } else {
            appearance = FlashAppearance.current(envelope: .paneRing)
        }
        let persistent = (params["persistent"] as? Bool) ?? false

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to trigger flash", data: nil)
        v2MainSync {
            guard let (ws, surfaceId) = v2ResolveTargetSurface(params: params, workspaceManager: workspaceManager) else {
                result = v2PanelTargetNotFound(params: params)
                return
            }

            v2MaybeFocusWindow(for: workspaceManager)
            v2MaybeSelectWorkspace(workspaceManager, workspace: ws)

            let request = ws.triggerFocusFlash(
                panelId: surfaceId, appearance: appearance, persistent: persistent,
                source: "socket", requestedAt: requestedAt
            )
            result = .ok([
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                "window_id": v2OrNull(v2ResolveWindowId(workspaceManager: workspaceManager)?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: v2ResolveWindowId(workspaceManager: workspaceManager)),
                "persistent": persistent,
                "flash_id": v2OrNull(request?.id.uuidString)
            ])
        }
        return result
    }

    /// CMUX-10: cancel an in-flight persistent flash on a single surface.
    /// Idempotent — succeeds even when no flash is registered (the operator
    /// or agent doesn't need to know the current state to cancel).
    private func v2PanelCancelFlash(params: [String: Any]) -> V2CallResult {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to cancel flash", data: nil)
        v2MainSync {
            guard let (ws, surfaceId) = v2ResolveTargetSurface(params: params, workspaceManager: workspaceManager) else {
                result = v2PanelTargetNotFound(params: params)
                return
            }

            ws.cancelPersistentFlash(panelId: surfaceId)
            result = .ok([
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId)
            ])
        }
        return result
    }

    /// Resolve the (workspaceId, surfaceId) pair for a metadata call.
    /// Resolves on the main actor via `v2MainSync`; safe to call from any
    /// queue. (The earlier comment claimed "Runs off-main" — it does not;
    /// the v2 metadata handlers reach this from a main-sync hop today.)
    private func v2ResolveSurfaceForMetadata(
        params: [String: Any]
    ) -> (workspaceId: UUID, surfaceId: UUID, workspaceManager: WorkspaceManager)? {
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return nil
        }
        return v2MainSync {
            let ws: Workspace?
            if let surfaceId = v2UUID(params, "surface_id") {
                ws = workspaceManager.workspaces.first(where: { $0.panels[surfaceId] != nil })
                guard let workspace = ws else { return nil }
                return (workspace.id, surfaceId, workspaceManager)
            }
            // Fallback: explicit workspace_id, then default to focused.
            guard let workspace = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                return nil
            }
            if let focused = workspace.focusedPanelId {
                return (workspace.id, focused, workspaceManager)
            }
            return nil
        }
    }

    private func v2PanelSetMetadata(params: [String: Any]) -> V2CallResult {
        guard let metadataObj = params["metadata"] as? [String: Any] else {
            return .err(code: "invalid_json", message: "metadata must be a JSON object", data: nil)
        }
        let lineageProjectionKeys: Set<String> = [
            MetadataKey.parentPanelId,
            MetadataKey.parentPanelRef,
            MetadataKey.parentPanelTitle,
            MetadataKey.panelOrigin,
            MetadataKey.panelOriginDetail,
        ]
        guard lineageProjectionKeys.isDisjoint(with: metadataObj.keys) else {
            return .err(code: "lineage_read_only", message: "parent_panel_id and panel_origin are read-only lineage projections", data: nil)
        }

        let modeStr = (v2String(params, "mode") ?? "merge").lowercased()
        guard let mode = PanelMetadataStore.WriteMode(rawValue: modeStr) else {
            return .err(code: "invalid_mode", message: "mode must be 'merge' or 'replace'", data: nil)
        }

        let sourceStr = (v2String(params, "source") ?? "explicit").lowercased()
        guard let source = MetadataSource(rawValue: sourceStr) else {
            return .err(code: "invalid_source", message: "source must be one of: explicit, declare, osc, heuristic", data: nil)
        }
        // C11-104 v2 (B5a) — `derived` is reserved for c11-internal
        // writers. External socket/CLI clients are rejected. Without
        // this gate, an agent could write `source=derived` and claim
        // their values are system-computed, nullifying the meaning
        // of the precedence tier.
        //
        // (C11-106 AC16) Logic moved to SocketMetadataSourceValidator
        // so the rejection contract is exercised in
        // c11Tests/SocketDerivedSourceRejectionTests.swift without
        // standing up a full socket frame loop.
        if let rejection = SocketMetadataSourceValidator.externalRejectionMessage(for: source) {
            return .err(code: rejection.code, message: rejection.message, data: nil)
        }

        // C11-165 COR-1: an empty or absent surface ref must never fall back
        // to the operator-focused surface on a write. `surface_id` is the
        // granularity-pinning key (workspace_id/tab_id only reach the
        // focused-surface fallback in v2ResolveSurfaceForMetadata).
        if let reject = v2RejectInvalidSurfaceRef(
            params,
            targetKeys: ["surface_id", "workspace_id", "tab_id"],
            requiredAnyOf: ["surface_id"]
        ) {
            return reject
        }

        guard let resolved = v2ResolveSurfaceForMetadata(params: params) else {
            return .err(code: "surface_not_found", message: "Panel not found", data: nil)
        }

        let attentionKeys = Set([
            MetadataKey.flag,
            MetadataKey.flagKind,
            MetadataKey.legacyFlagCallerSurfaceId,
            MetadataKey.flagCallerTabId,
            MetadataKey.flagCallerPanelId,
            MetadataKey.delegated,
            MetadataKey.delegatedBy,
            MetadataKey.suppressed,
        ])
        let existingAttention = PanelMetadataStore.shared.attentionSnapshot(
            workspaceId: resolved.workspaceId,
            surfaceId: resolved.surfaceId
        )
        if !attentionKeys.isDisjoint(with: metadataObj.keys)
            || (mode == .replace && (existingAttention.isFlagged || existingAttention.suppressed)) {
            return .err(
                code: "attention_requires_flag_method",
                message: "flag and delegation metadata must be changed through their methods",
                data: nil
            )
        }

        do {
            let result = try PanelMetadataStore.shared.setMetadata(
                workspaceId: resolved.workspaceId,
                surfaceId: resolved.surfaceId,
                partial: metadataObj,
                mode: mode,
                source: source
            )
            applyTitleDescriptionSideEffects(
                workspaceId: resolved.workspaceId,
                surfaceId: resolved.surfaceId,
                workspaceManager: resolved.workspaceManager,
                applied: result.applied,
                removedKeys: result.removedKeys,
                autoExpand: (params["auto_expand"] as? Bool) ?? true
            )
            // An agent wrapper declares its type as it starts. The last scan
            // saw the shell at its prompt, and nothing else rescans before
            // the 10 s sweep, so a detected `shell` would mask the agent
            // and refuse its mail routes until then (C11-553).
            if metadataObj[MetadataKey.terminalType] != nil {
                AgentDetector.shared.kick(workspaceId: resolved.workspaceId, panelId: resolved.surfaceId)
            }
            return .ok(buildMetadataOkPayload(
                workspaceId: resolved.workspaceId,
                surfaceId: resolved.surfaceId,
                workspaceManager: resolved.workspaceManager,
                result: result
            ))
        } catch let err as PanelMetadataStore.WriteError {
            return .err(code: err.code, message: err.message, data: err.detailData)
        } catch {
            return .err(code: "internal_error", message: "\(error)", data: nil)
        }
    }

    private func v2PanelGetMetadata(params: [String: Any]) -> V2CallResult {
        if let error = v2RejectUnresolvedTargetRefs(
            params, fallbackWorkspaceManager: v2ResolveWorkspaceManager(params: params)
        ) { return error }
        let keys: [String]?
        if params["keys"] is NSNull || params["keys"] == nil {
            keys = nil
        } else if let arr = v2StringArray(params, "keys") {
            keys = arr
        } else {
            return .err(code: "invalid_keys_param", message: "keys must be an array of strings", data: nil)
        }

        let includeSources = v2Bool(params, "include_sources") ?? false

        guard let resolved = v2ResolveSurfaceForMetadata(params: params) else {
            return .err(code: "surface_not_found", message: "Panel not found", data: nil)
        }

        let (storedMetadata, storedSources) = PanelMetadataStore.shared.getMetadata(
            workspaceId: resolved.workspaceId,
            surfaceId: resolved.surfaceId
        )

        var fullMetadata = storedMetadata
        var fullSources = storedSources
        if storedMetadata[MetadataKey.suppressed] as? Bool == true {
            fullMetadata[MetadataKey.delegated] = true
            if let source = storedSources[MetadataKey.suppressed] {
                fullSources[MetadataKey.delegated] = source
            }
        }
        let lineage = PanelLineage.shared.node(panelId: resolved.surfaceId)
        var parentPanelId = lineage?.parentPanelId
        var parentNode = parentPanelId.flatMap { PanelLineage.shared.node(panelId: $0) }
        // C11H-371: a relayed read names no parent or delegator outside the
        // caller's workspace, whichever keys it asks for.
        if let scope = SocketCommandContext.current?.relayReadScope {
            if parentPanelId != nil, parentNode?.workspaceId != scope.workspace {
                parentPanelId = nil
                parentNode = nil
            }
            if let owner = fullMetadata[MetadataKey.delegatedBy], !(owner is NSNull),
               (owner as? String).flatMap(UUID.init(uuidString:)).flatMap({ JournalCoordinator.shared.target(panelID: $0) })
                != scope.workspace {
                fullMetadata[MetadataKey.delegatedBy] = NSNull()
            }
        }
        fullMetadata[MetadataKey.parentPanelId] = v2OrNull(parentPanelId?.uuidString)
        fullMetadata[MetadataKey.parentPanelRef] = v2Ref(kind: .surface, uuid: parentPanelId)
        fullMetadata[MetadataKey.parentPanelTitle] = v2OrNull(parentNode?.lastTitle)
        fullMetadata[MetadataKey.panelOrigin] = (lineage?.origin ?? .unknown).rawValue
        fullMetadata[MetadataKey.panelOriginDetail] = v2OrNull(lineage?.originDetail)
        fullSources.removeValue(forKey: MetadataKey.parentPanelId)
        fullSources.removeValue(forKey: MetadataKey.parentPanelRef)
        fullSources.removeValue(forKey: MetadataKey.parentPanelTitle)
        fullSources.removeValue(forKey: MetadataKey.panelOrigin)
        fullSources.removeValue(forKey: MetadataKey.panelOriginDetail)
        fullMetadata["journal"] = JournalCoordinator.shared.readback(panelID: resolved.surfaceId)
        fullMetadata["supervisor"] = SupervisorMonitor.shared.readback(panel: resolved.surfaceId)
        // C11H-445: the delivery c11 uses for this panel and whether the panel
        // set it, so a sender can see it. Read-only; nothing is stored, and it
        // is computed only when the read asks for it. This handler runs on
        // main, so the read below is no second hop.
        if keys?.contains("mailbox_delivery") ?? true {
            let deliveryEffective: MailboxDeliveryPolicy.Effective? = v2MainSync {
                resolved.workspaceManager.workspaces.first(where: { $0.id == resolved.workspaceId })?
                    .mailboxDeliveryEffective(surfaceId: resolved.surfaceId)
            }
            fullMetadata["mailbox_delivery"] = deliveryEffective?.jsonObject ?? NSNull()
        }
        var metadataOut: [String: Any] = fullMetadata
        var sourcesOut: [String: [String: Any]] = fullSources
        if let filterKeys = keys {
            metadataOut = [:]
            sourcesOut = [:]
            for k in filterKeys {
                let storedKey = k == MetadataKey.delegated ? MetadataKey.suppressed : k
                if let v = fullMetadata[storedKey] { metadataOut[k] = v }
                if let s = fullSources[storedKey] { sourcesOut[k] = s }
            }
        }

        var payload: [String: Any] = [
            "workspace_id": resolved.workspaceId.uuidString,
            "workspace_ref": v2Ref(kind: .workspace, uuid: resolved.workspaceId),
            "surface_id": resolved.surfaceId.uuidString,
            "surface_ref": v2Ref(kind: .surface, uuid: resolved.surfaceId),
            "metadata": metadataOut
        ]
        if includeSources {
            payload["metadata_sources"] = sourcesOut
        }
        return .ok(payload)
    }

    private func v2PanelClearMetadata(params: [String: Any]) -> V2CallResult {
        let keys: [String]?
        if params["keys"] == nil || params["keys"] is NSNull {
            keys = nil
        } else if let arr = v2StringArray(params, "keys") {
            keys = arr
        } else {
            return .err(code: "invalid_keys_param", message: "keys must be an array of strings", data: nil)
        }
        let lineageProjectionKeys: Set<String> = [
            MetadataKey.parentPanelId,
            MetadataKey.parentPanelRef,
            MetadataKey.parentPanelTitle,
            MetadataKey.panelOrigin,
            MetadataKey.panelOriginDetail,
        ]
        guard keys.map({ lineageProjectionKeys.isDisjoint(with: $0) }) ?? true else {
            return .err(code: "lineage_read_only", message: "parent_panel_id and panel_origin are read-only lineage projections", data: nil)
        }

        let sourceStr = (v2String(params, "source") ?? "explicit").lowercased()
        guard let source = MetadataSource(rawValue: sourceStr) else {
            return .err(code: "invalid_source", message: "source must be one of: explicit, declare, osc, heuristic", data: nil)
        }
        // C11-104 v2 (B5a) — `derived` is reserved for c11-internal
        // writers. External socket/CLI clients are rejected. Without
        // this gate, an agent could write `source=derived` and claim
        // their values are system-computed, nullifying the meaning
        // of the precedence tier.
        //
        // (C11-106 AC16) Logic moved to SocketMetadataSourceValidator
        // so the rejection contract is exercised in
        // c11Tests/SocketDerivedSourceRejectionTests.swift without
        // standing up a full socket frame loop.
        if let rejection = SocketMetadataSourceValidator.externalRejectionMessage(for: source) {
            return .err(code: rejection.code, message: rejection.message, data: nil)
        }

        // C11-165 COR-1: reject empty/absent surface refs on this write;
        // never fall back to the operator-focused surface.
        if let reject = v2RejectInvalidSurfaceRef(
            params,
            targetKeys: ["surface_id", "workspace_id", "tab_id"],
            requiredAnyOf: ["surface_id"]
        ) {
            return reject
        }

        guard let resolved = v2ResolveSurfaceForMetadata(params: params) else {
            return .err(code: "surface_not_found", message: "Panel not found", data: nil)
        }

        let attentionKeys = Set([
            MetadataKey.flag,
            MetadataKey.flagKind,
            MetadataKey.legacyFlagCallerSurfaceId,
            MetadataKey.flagCallerTabId,
            MetadataKey.flagCallerPanelId,
            MetadataKey.delegated,
            MetadataKey.delegatedBy,
            MetadataKey.suppressed,
        ])
        let existingAttention = PanelMetadataStore.shared.attentionSnapshot(
            workspaceId: resolved.workspaceId,
            surfaceId: resolved.surfaceId
        )
        if keys.map({ !attentionKeys.isDisjoint(with: $0) })
            ?? (existingAttention.isFlagged || existingAttention.suppressed) {
            return .err(
                code: "attention_requires_flag_method",
                message: "flag and delegation metadata must be changed through their methods",
                data: nil
            )
        }

        do {
            let result = try PanelMetadataStore.shared.clearMetadata(
                workspaceId: resolved.workspaceId,
                surfaceId: resolved.surfaceId,
                keys: keys,
                source: source
            )
            applyTitleDescriptionSideEffects(
                workspaceId: resolved.workspaceId,
                surfaceId: resolved.surfaceId,
                workspaceManager: resolved.workspaceManager,
                applied: result.applied,
                removedKeys: result.removedKeys,
                autoExpand: false
            )
            return .ok(buildMetadataOkPayload(
                workspaceId: resolved.workspaceId,
                surfaceId: resolved.surfaceId,
                workspaceManager: resolved.workspaceManager,
                result: result
            ))
        } catch let err as PanelMetadataStore.WriteError {
            return .err(code: err.code, message: err.message, data: err.detailData)
        } catch {
            return .err(code: "internal_error", message: "\(error)", data: nil)
        }
    }
}
