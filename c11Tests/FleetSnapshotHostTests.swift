import AppKit
import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

@MainActor
final class FleetSnapshotHostTests: XCTestCase {
    private var previousApp: AppDelegate?
    private var previousManager: WorkspaceManager?
    private var app: AppDelegate!
    private var windows: [NSWindow] = []
    private var managers: [WorkspaceManager] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousApp = AppDelegate.shared
        previousManager = TerminalController.shared.workspaceManager
        app = AppDelegate()
        AppDelegate.shared = app
        // The fixtures' panels are agent rows by declared metadata, so nothing else may describe them (C11-759).
        // Their terminals stay cold: a started shell reports detected=shell, which rightly drops its row, at a
        // moment that varies run to run. A terminal starts by two paths, so hold both: the Ghostty surface, and
        // the headless hc start every persistent terminal asks for after a short grace (C11H-112, C11H-314).
        TerminalSurface.backgroundStartSink = { _, finish in finish() }
        TerminalSurface.headlessStartSink = { _, _ in }
        // A cold terminal has no tty, so the detector's 10 s sweep, which earlier tests' terminals keep running,
        // would retire a fixture's prompt cache report as a closed panel's.
        AgentDetector.shared.holdSweepsForTesting(true)
    }

    override func tearDown() {
        AgentDetector.shared.holdSweepsForTesting(false)
        TerminalSurface.backgroundStartSink = nil
        TerminalSurface.headlessStartSink = nil
        for window in windows { app.debugUnregisterMainWindow(window); window.close() }
        for manager in managers { for workspace in manager.workspaces { workspace.teardownAllPanels() } }
        windows = []; managers = []
        AppDelegate.shared = previousApp
        TerminalController.shared.workspaceManager = previousManager
        app = nil
        super.tearDown()
    }

    private func addWindow() -> (UUID, WorkspaceManager) {
        let id = UUID()
        let manager = WorkspaceManager()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("c11.main.\(id.uuidString)")
        app.registerMainWindow(window, windowId: id, workspaceManager: manager,
                               sidebarState: SidebarState(), sidebarSelectionState: SidebarSelectionState())
        windows.append(window); managers.append(manager)
        return (id, manager)
    }

    private func agent(_ workspace: Workspace, panel: UUID? = nil, model: String? = "fleet-fixture") throws -> UUID {
        let id = try XCTUnwrap(panel ?? workspace.focusedPanelId)
        var values: [String: Any] = [MetadataKey.terminalType: "claude-code", MetadataKey.description: "fixture description",
                                     MetadataKey.mailboxAddress: "fleet-\(id.uuidString)"]
        if let model { values[MetadataKey.model] = model }
        _ = try PanelMetadataStore.shared.setMetadata(workspaceId: workspace.id, surfaceId: id,
                                                       partial: values, mode: .merge, source: .explicit)
        workspace.setDerivedActivity(.working, forSurface: id)
        return id
    }

    private func envelope(_ encoded: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(encoded.utf8)) as? [String: Any])
    }

    private func request() async throws -> [String: Any] {
        let controller = TerminalController.shared
        let response = await Task.detached {
            controller.processCommandUsingSocketExecutionPolicy(#"{"id":549,"method":"system.fleet","params":{}}"#)
        }.value
        let reply = try envelope(response)
        XCTAssertEqual(reply["ok"] as? Bool, true, response)
        return try XCTUnwrap(reply["result"] as? [String: Any])
    }

    func testAllWindowsHiddenWorkspacesSourceParityAndReadOnlyLoop() async throws {
        let (firstWindow, firstManager) = addWindow()
        let (secondWindow, secondManager) = addWindow()
        let first = try XCTUnwrap(firstManager.selectedWorkspace)
        let hidden = firstManager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
        let background = try XCTUnwrap(secondManager.selectedWorkspace)
        let a = try agent(first)
        let b = try agent(hidden)
        let c = try agent(background, model: nil)
        let pane = try XCTUnwrap(first.bonsplitController.focusedPaneId)
        let plain = try XCTUnwrap(first.newTerminalSurface(inPane: pane, focus: false))
        let browser = try XCTUnwrap(first.newBrowserSurface(inPane: pane, focus: false, pendingHibernate: true))
        let markdown = try XCTUnwrap(first.newMarkdownPanel(inPane: pane, focus: false))
        // Even forged agent metadata must not turn a browser/markdown into an agent terminal.
        _ = try agent(first, panel: browser.id)
        _ = try agent(first, panel: markdown.id)
        let child = try XCTUnwrap(PanelLineage.shared.withCreator(a) {
            hidden.newTerminalSurface(inPane: hidden.bonsplitController.focusedPaneId!, focus: false)
        })
        let d = try agent(hidden, panel: child.id)
        _ = try PanelMetadataStore.shared.mutateAttention(workspaceId: hidden.id, surfaceId: b,
            flag: .raise("review ready", kind: PanelFlagKind(id: "merge-issue", name: "Merge Issue", color: .red, emoji: nil)),
            delegation: .delegate(ownerPanelId: a), callerPanelId: a)
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        PanelSeenTracker.shared.seed(panelId: b, at: stamp)
        PromptCacheReportStore.shared.record(.request(.init(at: Date(), provider: "anthropic", model: "fixture",
            inputTokens: 10, cacheReadTokens: 100, cacheWriteTokens: 0, ttl: 3600)), panelId: b)
        defer { PromptCacheReportStore.shared.remove(panelId: b) }
        let controller = TerminalController.shared
        let tree = controller.v2TreeWorkspaceNode(workspace: hidden, index: 1, selected: false)
        let treePanels = (tree["areas"] as? [[String: Any]] ?? []).flatMap { $0["panels"] as? [[String: Any]] ?? [] }
        let treeB = try XCTUnwrap(treePanels.first { $0["id"] as? String == b.uuidString })
        let mdReply = try envelope(controller.v2DispatchSurface("panel.get_metadata", id: 1,
            params: ["workspace_id": hidden.id.uuidString, "surface_id": b.uuidString]))
        let metadata = try XCTUnwrap((mdReply["result"] as? [String: Any])?["metadata"] as? [String: Any])
        let attention = PanelMetadataStore.shared.attentionSnapshot(workspaceId: hidden.id, surfaceId: b)
        let selected = managers.map(\.selectedWorkspaceId)
        let focused = [first, hidden, background].map(\.focusedPanelId)
        let fixturePanels = [(first, a), (hidden, b), (background, c), (hidden, d),
                             (first, plain.id), (first, browser.id), (first, markdown.id)]
        let beforeMetadata = fixturePanels.map {
            PanelMetadataStore.shared.getMetadata(workspaceId: $0.0.id, surfaceId: $0.1).metadata as NSDictionary
        }
        let unread = MailboxBadgeStore.shared.knownSummary(panelId: b)?.unread
        let tracked = MailboxBadgeStore.shared.isTracking(panelId: b)
        for _ in 0..<20 {
            let doc = try await request()
            XCTAssertEqual(doc["schema_version"] as? Int, 1)
            XCTAssertEqual(doc["serialization_on_main_thread"] as? Bool, false)
            let panels = try XCTUnwrap(doc["panels"] as? [[String: Any]])
            XCTAssertEqual(Set(panels.compactMap { $0["panel_id"] as? String }), Set([a,b,c,d].map(\.uuidString)))
            XCTAssertFalse(panels.contains { $0["panel_id"] as? String == plain.id.uuidString })
            let row = try XCTUnwrap(panels.first { $0["panel_id"] as? String == b.uuidString })
            XCTAssertEqual(row["window_id"] as? String, firstWindow.uuidString)
            XCTAssertEqual(row["workspace_title"] as? String, tree["title"] as? String)
            XCTAssertEqual(row["panel_title"] as? String, treeB["title"] as? String)
            XCTAssertEqual(row["last_seen_at"] as? String, treeB["last_seen_at"] as? String)
            XCTAssertEqual(row["being_seen"] as? Bool, treeB["being_seen"] as? Bool)
            XCTAssertEqual(row["description"] as? String, metadata[MetadataKey.description] as? String)
            XCTAssertEqual(row["model"] as? String, metadata[MetadataKey.model] as? String)
            XCTAssertEqual(row["flag_reason"] as? String, metadata[MetadataKey.flag] as? String)
            XCTAssertEqual(row["delegated"] as? Bool, true)
            XCTAssertEqual(row["delegated_by"] as? String, a.uuidString)
            XCTAssertEqual(row["mailbox_address"] as? String, metadata[MetadataKey.mailboxAddress] as? String)
            XCTAssertEqual(row["mailbox_unread_count"] as? Int, unread)
            XCTAssertEqual((row["prompt_cache"] as? NSDictionary), treeB["prompt_cache"] as? NSDictionary)
            XCTAssertTrue((row["flag_kind"] as? [String: Any])?["emoji"] is NSNull)
            let childRow = try XCTUnwrap(panels.first { $0["panel_id"] as? String == d.uuidString })
            XCTAssertEqual(childRow["parent_panel_id"] as? String, a.uuidString)
            let unknown = try XCTUnwrap(panels.first { $0["panel_id"] as? String == c.uuidString })
            XCTAssertEqual(unknown["window_id"] as? String, secondWindow.uuidString)
            for field in ["model", "model_label", "flag_reason", "flag_kind", "delegated_by", "parent_panel_id", "last_turn_end", "prompt_cache"] {
                XCTAssertTrue(unknown[field] is NSNull, field)
            }
        }
        XCTAssertEqual(managers.map(\.selectedWorkspaceId), selected)
        XCTAssertEqual([first, hidden, background].map(\.focusedPanelId), focused)
        for (index, fixture) in fixturePanels.enumerated() {
            XCTAssertEqual(PanelMetadataStore.shared.getMetadata(workspaceId: fixture.0.id, surfaceId: fixture.1).metadata as NSDictionary,
                           beforeMetadata[index], "fleet changed fixture panel \(fixture.1)")
        }
        XCTAssertEqual(PanelMetadataStore.shared.attentionSnapshot(workspaceId: hidden.id, surfaceId: b), attention)
        XCTAssertEqual(PanelSeenTracker.shared.storedLastSeenAt(panelId: b), stamp)
        XCTAssertEqual(MailboxBadgeStore.shared.isTracking(panelId: b), tracked)
        XCTAssertEqual(MailboxBadgeStore.shared.knownSummary(panelId: b)?.unread, unread)
    }

    func testCopiedRecordsSurviveCloseAndCreationBeforeSerialization() async throws {
        let (_, manager) = addWindow()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let id = try agent(workspace)
        let captured = TerminalController.shared.captureFleetSnapshot()
        workspace.teardownAllPanels()
        let created = manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
        let newId = try agent(created)
        let before = await Task.detached { captured.document() }.value
        let old = try XCTUnwrap((before["panels"] as? [[String: Any]])?.first)
        XCTAssertEqual(old["panel_id"] as? String, id.uuidString)
        XCTAssertEqual(old["description"] as? String, "fixture description")
        let after = try await request()
        XCTAssertEqual((after["panels"] as? [[String: Any]])?.compactMap { $0["panel_id"] as? String }, [newId.uuidString])
    }

    func testUnreadCountMatchesRealMailboxAndUnknownDoesNotStartTracking() async throws {
        let (_, manager) = addWindow()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let known = try agent(workspace)
        let other = try XCTUnwrap(workspace.newTerminalSurface(inPane: workspace.bonsplitController.focusedPaneId!, focus: false))
        let unknown = try agent(workspace, panel: other.id)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let badges = MailboxBadgeStore(mailboxesRoot: { _ in root })
        defer { badges.forget(panelId: known); try? FileManager.default.removeItem(at: root) }
        let inbox = try XCTUnwrap(badges.inboxURL(workspaceId: workspace.id, panelId: known))
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let id = MailboxULID.encode(timestampMs: 1_700_000_000_000,
                                    random: [UInt8](repeating: 7, count: MailboxULID.randomByteCount))
        let message: [String: Any] = ["version": 1, "id": id, "from": "fixture", "body": "unread"]
        try JSONSerialization.data(withJSONObject: message).write(to: inbox.appendingPathComponent("\(id).msg"))
        badges.track(panelId: known, workspaceId: workspace.id)
        let deadline = Date().addingTimeInterval(30)
        while badges.knownSummary(panelId: known) == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(badges.knownSummary(panelId: known)?.unread, 1)
        let existing = MailboxPanelMail.summary(inbox: inbox)
        for _ in 0..<20 {
            let copy = TerminalController.shared.captureFleetSnapshot(mailboxBadges: badges)
            let document = await Task.detached { copy.document() }.value
            let rows = try XCTUnwrap(document["panels"] as? [[String: Any]])
            XCTAssertEqual(rows.first { $0["panel_id"] as? String == known.uuidString }?["mailbox_unread_count"] as? Int,
                           existing.unread)
            XCTAssertTrue(rows.first { $0["panel_id"] as? String == unknown.uuidString }?["mailbox_unread_count"] is NSNull)
        }
        XCTAssertEqual(MailboxPanelMail.summary(inbox: inbox), existing)
        XCTAssertEqual(badges.knownSummary(panelId: known), existing)
        XCTAssertFalse(badges.isTracking(panelId: unknown))
    }

    func testUnknownCacheHasExplicitNullsAndDetectedShellIsExcluded() async throws {
        let (_, manager) = addWindow()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let id = try agent(workspace)
        PromptCacheReportStore.shared.record(.unknown, panelId: id)
        defer { PromptCacheReportStore.shared.remove(panelId: id) }
        let first = try await request()
        let row = try XCTUnwrap((first["panels"] as? [[String: Any]])?.first)
        let cache = try XCTUnwrap(row["prompt_cache"] as? [String: Any])
        XCTAssertEqual(cache["state"] as? String, "unknown")
        for key in ["basis", "lifetime_seconds", "requested_at", "cold_at", "reset", "prompt_tokens", "misses"] {
            XCTAssertTrue(cache[key] is NSNull, key)
        }
        workspace.setDetectedTerminalType("shell", forSurface: id)
        let second = try await request()
        XCTAssertEqual((second["panels"] as? [Any])?.count, 0)
    }

    func testFiftyWorkspacesTwoHundredPanelsStayBelowMainBudget() async throws {
        // Check this test's own workspaces and panels: the snapshot covers every
        // registered window, and other state in the host process (a Recovered
        // workspace that adopts an earlier test's hc terminals, C11H-311) can
        // land in one of this test's windows beside them.
        var ownWindowIds: Set<String> = []
        var ownManagers: [WorkspaceManager] = []
        var agentWorkspaces: [UUID: Workspace] = [:]
        for _ in 0..<2 {
            let (windowId, manager) = addWindow()
            ownWindowIds.insert(windowId.uuidString)
            ownManagers.append(manager)
            for index in 0..<25 {
                let ws = index == 0 ? manager.workspaces[0] : manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
                let first = try agent(ws)
                agentWorkspaces[first] = ws
                let pane = try XCTUnwrap(ws.bonsplitController.focusedPaneId)
                for _ in 0..<3 {
                    let id = try agent(ws, panel: XCTUnwrap(ws.newTerminalSurface(inPane: pane, focus: false)).id)
                    agentWorkspaces[id] = ws
                }
            }
        }
        XCTAssertEqual(agentWorkspaces.count, 200)
        let expectedPanelIds = Set(agentWorkspaces.keys.map(\.uuidString))
        let expectedWorkspaceIds = Set(agentWorkspaces.values.map(\.id.uuidString))
        XCTAssertEqual(expectedWorkspaceIds.count, 50)
        var costs: [Double] = []
        func managerWorkspaceIds() -> Set<String> { Set(ownManagers.flatMap { $0.workspaces.map(\.id.uuidString) }) }
        for _ in 0..<30 {
            let workspaceIdsBefore = managerWorkspaceIds()
            let doc = try await request()
            let workspaceIdsAfter = managerWorkspaceIds()
            XCTAssertGreaterThanOrEqual(doc["workspace_count"] as? Int ?? 0, 50)
            let workspaceRows = try XCTUnwrap(doc["workspaces"] as? [[String: Any]])
            // Rows under this test's windows match its managers' workspaces, one row each.
            // A Recovered workspace can join a window while main serves the request, before or
            // after the copy, so it may be listed or not; everything there throughout must be
            // listed, and nothing else (C11-759).
            let ownWorkspaceRows = workspaceRows.filter { ownWindowIds.contains($0["window_id"] as? String ?? "") }
                .compactMap { $0["id"] as? String }
            XCTAssertEqual(ownWorkspaceRows.count, Set(ownWorkspaceRows).count, "no duplicate workspace rows")
            XCTAssertEqual(workspaceIdsBefore.intersection(workspaceIdsAfter).subtracting(ownWorkspaceRows), [],
                           "every workspace the windows held is listed")
            XCTAssertEqual(Set(ownWorkspaceRows).subtracting(workspaceIdsBefore.union(workspaceIdsAfter)), [],
                           "no workspace the windows never held is listed")
            XCTAssertTrue(expectedWorkspaceIds.isSubset(of: Set(ownWorkspaceRows)),
                          "every workspace this test made is in the snapshot")
            let panelRows = try XCTUnwrap(doc["panels"] as? [[String: Any]])
            let ownRows = panelRows.filter { expectedWorkspaceIds.contains($0["workspace_id"] as? String ?? "") }
            let ownPanelIds = ownRows.compactMap { $0["panel_id"] as? String }
            let missing = expectedPanelIds.subtracting(ownPanelIds)
            XCTAssertEqual(ownPanelIds.count, Set(ownPanelIds).count, "no duplicate agent rows")
            XCTAssertEqual(Set(ownPanelIds), expectedPanelIds,
                           "missing agent rows: \(missingPanelDiagnostics(missing, agentWorkspaces)); " +
                           "unexpected: \(Set(ownPanelIds).subtracting(expectedPanelIds).sorted())")
            costs.append(try XCTUnwrap(doc["main_copy_duration_ms"] as? Double))
        }
        // The premise, checked: no fixture terminal reached a shell by either
        // path. The samples above span seconds, well past the headless grace.
        let started = agentWorkspaces.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { id -> String? in
            guard let panel = agentWorkspaces[id]?.terminalPanel(for: id) else { return nil }
            return startedDescription(panel)
        }
        XCTAssertEqual(started, [], "fixture terminals must stay cold")
        costs.sort()
        print("FLEET_BENCH workspaces=50 panels=200 samples=30 main_max_ms=\(costs.last!) main_p95_ms=\(costs[28])")
        XCTAssertLessThan(costs.last!, 50)
    }

    /// Why each expected agent row is missing: its detected kind, declared
    /// kind, and whether the panel is still in its workspace.
    private func missingPanelDiagnostics(_ missing: Set<String>, _ workspaces: [UUID: Workspace]) -> String {
        missing.sorted().map { idString in
            guard let id = UUID(uuidString: idString), let workspace = workspaces[id] else { return idString }
            let declared = PanelMetadataStore.shared.getMetadata(workspaceId: workspace.id, surfaceId: id)
                .metadata[MetadataKey.terminalType] as? String
            let started = workspace.terminalPanel(for: id).flatMap(startedDescription) ?? "cold"
            return "\(idString) detected=\(workspace.detectedTerminalTypesByPanel[id] ?? "nil") " +
                "declared=\(declared ?? "nil") inWorkspace=\(workspace.panels[id] != nil) started=\(started)"
        }.joined(separator: "; ")
    }

    /// How a fixture terminal started, or nil while it is cold: a Ghostty
    /// surface, or an hc terminal that exists in the core.
    private func startedDescription(_ panel: TerminalPanel) -> String? {
        if panel.surface.surface != nil { return "\(panel.id.uuidString) native" }
        switch panel.surface.hcSession?.lifecycle {
        case .live?: return "\(panel.id.uuidString) hc-live"
        case .ended?: return "\(panel.id.uuidString) hc-ended"
        default: return nil
        }
    }

    func testTimeoutReturnsWhileMainIsBusyAndAbandonsQueuedCapture() throws {
        let controller = TerminalController.shared
        let result = SelectionReadOperation<String>(timeout: 2)
        XCTAssertTrue(result.beginCapture())
        DispatchQueue.global().async {
            result.complete(controller.v2FleetWorker(id: 549, params: [:], timeout: 0.02))
        }
        // Holding main proves this path cannot call DispatchQueue.main.sync.
        let reply = try envelope(XCTUnwrap(result.wait()))
        XCTAssertEqual((reply["error"] as? [String: Any])?["code"] as? String, "main_thread_timeout")
    }

    func testCLIUsesOneFleetRequestAndPrintsJSONAndTable() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let cli = try XCTUnwrap(Bundle.main.resourceURL).appendingPathComponent("bin/c11")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: cli.path), cli.path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [root.appendingPathComponent("tests/test_cli_fleet.py").path]
        var environment = ProcessInfo.processInfo.environment.filter {
            !$0.key.hasPrefix("C11_SOCKET") && !$0.key.hasPrefix("CMUX_SOCKET")
        }
        environment["C11_CLI"] = cli.path
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output; process.standardError = output
        try process.run()
        process.waitUntilExit()
        let text = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        print(text)
        XCTAssertEqual(process.terminationStatus, 0, text)
    }
}
