import XCTest
@testable import c11

/// Exercise the real command router with a focused panel available: a stale
/// explicit target must fail before any read can resolve that focused panel.
@MainActor
final class PanelReadTargetRoutingTests: XCTestCase {
    private func call(_ controller: TerminalController, _ method: String,
                      _ params: [String: Any]) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: ["id": 478, "method": method, "params": params])
        let command = String(decoding: data, as: UTF8.self)
        let response = await Task.detached {
            controller.processCommandUsingSocketExecutionPolicy(command)
        }.value
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
    }

    private func checkFocusedRead(_ method: String) async throws {
        let manager = WorkspaceManager()
        let workspace = manager.addWorkspace(select: true, autoWelcomeIfNeeded: false)
        let panelID = try XCTUnwrap(workspace.focusedPanelId)
        let controller = TerminalController.makeForTesting()
        controller.setActiveWorkspaceManager(manager)
        let ordinal = controller.surfaceOrdinal(forSurfaceUUID: panelID)
        for valid in [panelID.uuidString, "panel:\(ordinal)"] {
            let before = try await call(controller, method, ["panel_id": valid])
            XCTAssertEqual(before["ok"] as? Bool, true, "\(method): \(before)")
            let result = try XCTUnwrap(before["result"] as? [String: Any])
            XCTAssertEqual(result["panel_id"] as? String, panelID.uuidString)
            for key in ["panel_id", "surface_id", "tab_id"] {
                for stale in ["panel:999999999", UUID().uuidString] {
                    let response = try await call(controller, method, [key: stale])
                    XCTAssertEqual(response["ok"] as? Bool, false, "\(method) \(key): \(response)")
                    XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? String, "not_found")
                    XCTAssertNil(response["result"], "Stale target exposed another panel's data")
                }
            }
            let after = try await call(controller, method, ["panel_id": valid])
            XCTAssertEqual(after["ok"] as? Bool, true)
            XCTAssertEqual((after["result"] as? [String: Any])?["panel_id"] as? String, panelID.uuidString)
        }
    }

    func testMetadataStaleTargetNeverReadsFocusedPanel() async throws {
        try await checkFocusedRead("panel.get_metadata")
    }

    func testTitlebarStaleTargetNeverReadsFocusedPanel() async throws {
        try await checkFocusedRead("panel.get_titlebar_state")
    }

    func testWorkerReadsRejectStaleTargetsThroughCommandRouter() async throws {
        let controller = TerminalController.makeForTesting()
        let missingPanelID = UUID()
        let knownOrdinal = controller.surfaceOrdinal(forSurfaceUUID: missingPanelID)
        for method in ["panel.read_text", "panel.read_selection", "panel.input_state"] {
            for key in ["panel_id", "surface_id", "tab_id"] {
                for stale in ["panel:999999999", missingPanelID.uuidString, "panel:\(knownOrdinal)"] {
                    let response = try await call(controller, method, [key: stale])
                    XCTAssertEqual(response["ok"] as? Bool, false, "\(method) \(key): \(response)")
                    XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? String, "not_found", "\(method) \(key): \(response)")
                    XCTAssertNil(response["result"])
                }
            }
        }
    }
}

/// C11-165 COR-1 — empty/absent surface-ref rejection (the logic-suite half
/// of COR-4). `SocketSurfaceRefValidator` is the pure seam the v2/v1 write
/// handlers invoke (`v2RejectInvalidSurfaceRef`, `v1RejectMissingTabRef`), so
/// the rejection contract is exercised here in `c11LogicTests` — no socket
/// frame loop, no `TerminalController.shared` (which would unlink the prod
/// socket, per CLAUDE.md / C11-105). This file is a `c11LogicTests` member;
/// the *wiring* proof (that a real handler calls this seam) lives in the
/// host-target `SocketSurfaceRefRejectionWiringTests`.
final class SocketPanelRefValidatorTests: XCTestCase {

    // MARK: - classify(): the three raw states

    func testClassifyDistinguishesAbsentEmptyPresent() {
        // Missing key → absent.
        XCTAssertEqual(SocketPanelRefValidator.classify(([String: Any]())["surface_id"]), .absent)
        // Explicit JSON null → absent.
        XCTAssertEqual(SocketPanelRefValidator.classify(NSNull()), .absent)
        // Empty / whitespace-only string → empty.
        XCTAssertEqual(SocketPanelRefValidator.classify(""), .empty)
        XCTAssertEqual(SocketPanelRefValidator.classify("   "), .empty)
        XCTAssertEqual(SocketPanelRefValidator.classify("\t\n"), .empty)
        // Non-string, non-null (malformed ref) → empty.
        XCTAssertEqual(SocketPanelRefValidator.classify(42), .empty)
        // Valid string → present, trimmed.
        XCTAssertEqual(SocketPanelRefValidator.classify("  surface:3  "), .present("surface:3"))
        XCTAssertEqual(SocketPanelRefValidator.classify("6E7C…"), .present("6E7C…"))
    }

    // MARK: - rejection(): empty_ref

    func testPresentButEmptyPinnedRefIsEmptyRef() {
        let r = SocketPanelRefValidator.rejection(
            params: ["surface_id": ""],
            targetKeys: ["surface_id", "workspace_id", "tab_id"],
            requiredAnyOf: ["surface_id"]
        )
        XCTAssertEqual(r?.code, SocketPanelRefValidator.emptyRefCode)
    }

    func testWhitespaceOnlyRefIsEmptyRef() {
        let r = SocketPanelRefValidator.rejection(
            params: ["surface_id": "   "],
            targetKeys: ["surface_id"],
            requiredAnyOf: ["surface_id"]
        )
        XCTAssertEqual(r?.code, SocketPanelRefValidator.emptyRefCode)
    }

    func testEmptyNonRequiredTargetKeyStillRejects() {
        // An explicitly-empty ref is always a bug even if it is not the
        // required/pinning key — the caller clearly meant to target something.
        let r = SocketPanelRefValidator.rejection(
            params: ["surface_id": "surface:3", "workspace_id": ""],
            targetKeys: ["surface_id", "workspace_id", "tab_id"],
            requiredAnyOf: ["surface_id"]
        )
        XCTAssertEqual(r?.code, SocketPanelRefValidator.emptyRefCode)
    }

    // MARK: - rejection(): missing_ref (no focused fallback)

    func testAbsentPinnedRefIsMissingRef() {
        let r = SocketPanelRefValidator.rejection(
            params: [:],
            targetKeys: ["surface_id", "workspace_id", "tab_id"],
            requiredAnyOf: ["surface_id"]
        )
        XCTAssertEqual(r?.code, SocketPanelRefValidator.missingRefCode)
    }

    func testExplicitNullPinnedRefIsMissingRef() {
        let r = SocketPanelRefValidator.rejection(
            params: ["surface_id": NSNull()],
            targetKeys: ["surface_id"],
            requiredAnyOf: ["surface_id"]
        )
        XCTAssertEqual(r?.code, SocketPanelRefValidator.missingRefCode)
    }

    func testCoarserRefDoesNotSatisfyPinnedRequirement() {
        // The audit's escape hatch: a `--workspace`-only write must NOT pass,
        // because the resolver still falls to `workspace.focusedPanelId`.
        // `requiredAnyOf` is the granularity-pinning key (surface_id), so a
        // workspace_id-only call is missing_ref.
        let r = SocketPanelRefValidator.rejection(
            params: ["workspace_id": "workspace:2"],
            targetKeys: ["surface_id", "workspace_id", "tab_id"],
            requiredAnyOf: ["surface_id"]
        )
        XCTAssertEqual(r?.code, SocketPanelRefValidator.missingRefCode)
    }

    // MARK: - rejection(): accept

    func testValidPinnedRefIsAccepted() {
        XCTAssertNil(SocketPanelRefValidator.rejection(
            params: ["surface_id": "surface:3"],
            targetKeys: ["surface_id", "workspace_id", "tab_id"],
            requiredAnyOf: ["surface_id"]
        ))
    }

    func testRenameAcceptsEitherSurfaceOrTabId() {
        // rename pins on surface_id OR tab_id (both resolve to a surface id).
        XCTAssertNil(SocketPanelRefValidator.rejection(
            params: ["tab_id": "tab:5"],
            targetKeys: ["surface_id", "tab_id", "workspace_id"],
            requiredAnyOf: ["surface_id", "tab_id"]
        ))
    }

    func testMixedValidAndEmptyIsRejectedNotIgnored() {
        // A valid surface_id present alongside an empty tab_id must still be
        // rejected — an empty ref is never silently ignored.
        let r = SocketPanelRefValidator.rejection(
            params: ["surface_id": "surface:3", "tab_id": ""],
            targetKeys: ["surface_id", "tab_id", "workspace_id"],
            requiredAnyOf: ["surface_id", "tab_id"]
        )
        XCTAssertEqual(r?.code, SocketPanelRefValidator.emptyRefCode)
    }

    // MARK: - v1 tab-scoped shape (set_status / set_progress / log)

    func testV1TabWriteRequiresTab() {
        // v1 sidebar-metadata writes are tab-scoped; the pinning key is `tab`.
        XCTAssertEqual(
            SocketPanelRefValidator.rejection(
                params: [:], targetKeys: ["tab"], requiredAnyOf: ["tab"]
            )?.code,
            SocketPanelRefValidator.missingRefCode
        )
        XCTAssertEqual(
            SocketPanelRefValidator.rejection(
                params: ["tab": ""], targetKeys: ["tab"], requiredAnyOf: ["tab"]
            )?.code,
            SocketPanelRefValidator.emptyRefCode
        )
        XCTAssertNil(
            SocketPanelRefValidator.rejection(
                params: ["tab": "tab:2"], targetKeys: ["tab"], requiredAnyOf: ["tab"]
            )
        )
    }
}

final class TerminalReadCompletionTests: XCTestCase {
    func testFirstCompletionWins() {
        let completion = TerminalReadCompletion<String>(deadline: .now() + 1)
        XCTAssertTrue(completion.complete("first"))
        XCTAssertFalse(completion.complete("second"))
        XCTAssertEqual(completion.wait(), "first")
    }

    func testCallerReturnsAndLateProducerCannotPublish() {
        let completion = TerminalReadCompletion<String>(deadline: .now() + 0.03)
        let started = ProcessInfo.processInfo.systemUptime
        XCTAssertNil(completion.wait())
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 10, "a backstop over the 0.03 s deadline")
        XCTAssertTrue(completion.isAbandoned)
        XCTAssertFalse(completion.complete("late result"))
    }

    func testSecondHopSharesOriginalDeadline() {
        // 1 s for the first hop to complete and be read; the test then waits past the deadline.
        let deadline = DispatchTime.now() + 1
        let first = TerminalReadCompletion<Int>(deadline: deadline)
        XCTAssertTrue(first.complete(1))
        XCTAssertEqual(first.wait(), 1)
        _ = DispatchSemaphore(value: 0).wait(timeout: deadline + 0.01)
        let second = TerminalReadCompletion<Int>(deadline: deadline)
        XCTAssertTrue(second.isAbandoned)
        XCTAssertFalse(second.complete(2))
        XCTAssertNil(second.wait())
    }
}

final class TerminalReadBytesTests: XCTestCase {
    func testViewportUnicodeAndLineTailParity() {
        var bytes = TerminalReadBytes()
        bytes.viewport = Data("one\nλ雪\nthree\n".utf8)
        XCTAssertEqual(bytes.formatted(includeScrollback: false, lineLimit: nil), "one\nλ雪\nthree\n")
        XCTAssertEqual(bytes.formatted(includeScrollback: false, lineLimit: 2), "three\n")
    }

    func testScrollbackUsesMostCompleteCandidateAndPreservesEmptyRegion() {
        var bytes = TerminalReadBytes()
        bytes.screen = Data("screen\n".utf8)
        bytes.history = Data("history1\nhistory2".utf8)
        bytes.active = Data("active".utf8)
        XCTAssertEqual(bytes.formatted(includeScrollback: true, lineLimit: nil), "history1\nhistory2\nactive")
        XCTAssertEqual(bytes.formatted(includeScrollback: true, lineLimit: 2), "history2\nactive")
        bytes = TerminalReadBytes()
        XCTAssertNil(bytes.formatted(includeScrollback: true, lineLimit: nil))
        bytes.screen = Data()
        XCTAssertEqual(bytes.formatted(includeScrollback: true, lineLimit: nil), "")
    }
}

/// C11H-104: `close-panel --panel panel:145` printed `OK panel:146`. The reply
/// minted the ref after the close had released the panel's durable number.
/// It must name the ref the panel had before the close.
@MainActor
final class ClosePanelReplyRefTests: XCTestCase {
    private func call(_ controller: TerminalController, _ method: String,
                      _ params: [String: Any]) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: ["id": 104, "method": method, "params": params])
        let command = String(decoding: data, as: UTF8.self)
        let response = await Task.detached {
            controller.processCommandUsingSocketExecutionPolicy(command)
        }.value
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
    }

    /// A closed panel's released number is minted again when something reads
    /// its ref (`c11 family` does). The ref it had before must stop resolving
    /// and stop being known, so C11-576's guard fails it closed instead of
    /// letting a handler fall back to the focused panel.
    func testAReMintedClosedPanelsOldRefIsNoLongerKnown() async throws {
        let manager = WorkspaceManager()
        let workspace = manager.addWorkspace(select: true, autoWelcomeIfNeeded: false)
        let registry = PanelAllocationRegistry(fileURL: nil)
        PanelLineage.shared.addPanelClosedForGoodObserver { [weak registry] ids in
            MainActor.assumeIsolated { registry?.releasePanels(ids) }
        }
        let controller = TerminalController.makeForTesting(panelAllocations: registry)
        controller.setActiveWorkspaceManager(manager)
        let created = try await call(controller, "panel.create", ["workspace_id": workspace.id.uuidString, "type": "terminal"])
        let createdResult = try XCTUnwrap(created["result"] as? [String: Any], "\(created)")
        let createdID = try XCTUnwrap((createdResult["panel_id"] as? String) ?? (createdResult["surface_id"] as? String))
        let uuid = try XCTUnwrap(UUID(uuidString: createdID))
        let refBefore = try XCTUnwrap(controller.v2Ref(kind: .surface, uuid: uuid) as? String)
        XCTAssertTrue(controller.v2KnownRefs.contains(refBefore))

        if workspace.focusedPanelId != uuid { workspace.focusPanel(uuid) }
        let closed = try await call(controller, "panel.close", [:])
        XCTAssertEqual(closed["ok"] as? Bool, true, "\(closed)")

        let refNow = try XCTUnwrap(controller.v2Ref(kind: .surface, uuid: uuid) as? String)
        XCTAssertNotEqual(refNow, refBefore, "the close no longer released the panel's number, so this test no longer re-mints")
        XCTAssertNil(controller.v2ResolveHandleRef(refBefore))
        XCTAssertFalse(controller.v2KnownRefs.contains(refBefore),
                       "\(refBefore) names nothing now, so the target guard must not admit it")
    }

    func testClosePanelReportsTheRefThePanelHadBeforeTheClose() async throws {
        let manager = WorkspaceManager()
        let workspace = manager.addWorkspace(select: true, autoWelcomeIfNeeded: false)
        // The app releases a closed panel's durable number through this
        // observer (`PanelAllocationRegistry.installCloseObserver`); wire the
        // same release to this test's own registry so the close behaves as in
        // the app. Held weakly: it does nothing once the test ends.
        let registry = PanelAllocationRegistry(fileURL: nil)
        PanelLineage.shared.addPanelClosedForGoodObserver { [weak registry] ids in
            MainActor.assumeIsolated { registry?.releasePanels(ids) }
        }
        let controller = TerminalController.makeForTesting(panelAllocations: registry)
        controller.setActiveWorkspaceManager(manager)
        let initiallyFocused = try XCTUnwrap(workspace.focusedPanelId)
        let created = try await call(controller, "panel.create", ["workspace_id": workspace.id.uuidString, "type": "terminal"])
        XCTAssertEqual(created["ok"] as? Bool, true, "\(created)")
        let createdResult = try XCTUnwrap(created["result"] as? [String: Any])
        let createdID = try XCTUnwrap((createdResult["panel_id"] as? String) ?? (createdResult["surface_id"] as? String))
        let uuid = try XCTUnwrap(UUID(uuidString: createdID))
        let refBefore = "panel:\(controller.surfaceOrdinal(forSurfaceUUID: uuid))"
        let liveTitle = try XCTUnwrap(workspace.panelTitle(panelId: uuid) ?? workspace.panels[uuid]?.displayTitle)

        // Keep focus on its sibling and close this panel by UUID. This verifies
        // the response echoes the requested target, not the focused panel.
        workspace.focusPanel(initiallyFocused)
        XCTAssertEqual(workspace.focusedPanelId, initiallyFocused)
        let close = controller.v2PanelClose(params: [
            "workspace_id": workspace.id.uuidString,
            "surface_id": createdID,
            "expected_title": liveTitle,
        ])
        let rawResult: Any
        switch close {
        case .ok(let value): rawResult = value
        case .err(let code, let message, let data):
            XCTFail("Close failed: \(code): \(message) \(String(describing: data))")
            return
        }
        let result = try XCTUnwrap(LegacyWireAliases.completeResult(rawResult) as? [String: Any])
        XCTAssertEqual((result["panel_id"] as? String) ?? (result["surface_id"] as? String), createdID)
        let refAfter = try XCTUnwrap((result["panel_ref"] as? String) ?? (result["surface_ref"] as? String), "\(result)")
        XCTAssertEqual(LegacyWireAliases.canonicalHandle(refAfter), LegacyWireAliases.canonicalHandle(refBefore),
                       "close reported a ref the panel never had")
        XCTAssertEqual(result["panel_title"] as? String, liveTitle, "close must echo the live panel title")
        XCTAssertNotNil(result["workspace_id"], "existing close JSON fields remain present")
        XCTAssertNotNil(result["workspace_ref"], "existing close JSON fields remain present")
        XCTAssertNotNil(result["panel_id"], "existing close JSON fields remain present")
        XCTAssertNotNil(result["panel_ref"], "existing close JSON fields remain present")
        XCTAssertNotNil(result["window_id"], "existing close JSON fields remain present")
        XCTAssertNotNil(result["window_ref"], "existing close JSON fields remain present")
        XCTAssertNotNil(result["session_end"], "existing close JSON fields remain present")
        XCTAssertNil(workspace.panels[uuid])
    }

    func testCloseTitleMismatchRefusesAndLeavesTargetOpen() async throws {
        let manager = WorkspaceManager()
        let workspace = manager.addWorkspace(select: true, autoWelcomeIfNeeded: false)
        let controller = TerminalController.makeForTesting(panelAllocations: PanelAllocationRegistry(fileURL: nil))
        controller.setActiveWorkspaceManager(manager)
        let panelId = try XCTUnwrap(workspace.focusedPanelId)
        let liveTitle = try XCTUnwrap(workspace.panelTitle(panelId: panelId) ?? workspace.panels[panelId]?.displayTitle)
        let mismatch = "not the live title: \(liveTitle)"
        let sibling = try await call(controller, "panel.create", [
            "workspace_id": workspace.id.uuidString,
            "type": "terminal",
        ])
        XCTAssertEqual(sibling["ok"] as? Bool, true, "\(sibling)")

        let close = controller.v2PanelClose(params: [
            "workspace_id": workspace.id.uuidString,
            "surface_id": panelId.uuidString,
            "expected_title": mismatch,
        ])
        guard case .err(let code, _, _) = close else {
            XCTFail("A title mismatch must refuse, got \(close)")
            return
        }
        XCTAssertEqual(code, "title_mismatch")
        XCTAssertEqual(workspace.panels[panelId]?.id, panelId,
                       "A mismatch must leave the requested target panel open")
        XCTAssertEqual(workspace.panels.count, 2)
    }
}

/// C11-576: an explicit routing target that names nothing fails closed on
/// every method, through the real command router (main-actor and socket-worker
/// paths alike). Before the fix a short ref from an earlier launch read as an
/// absent key and resolved to the selected workspace or focused panel.
@MainActor
final class ExplicitTargetFailClosedRouterTests: XCTestCase {
    private func call(_ controller: TerminalController, _ method: String,
                      _ params: [String: Any]) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: ["id": 576, "method": method, "params": params])
        let command = String(decoding: data, as: UTF8.self)
        let response = await Task.detached {
            controller.processCommandUsingSocketExecutionPolicy(command)
        }.value
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
    }

    private typealias Row = (method: String, key: String, extra: [String: Any])

    /// The methods behind new-panel, new-area, new-workspace, launch-agent,
    /// list-panels, send, send-key, the sidebar reads, browser and markdown
    /// open, metadata writes, rename and flags. Each row names the routing key
    /// under test and the method's other required params. Three tests share
    /// the rows: each probe is a real router round trip, and all of them in
    /// one test ran past XCTest's 60 s allowance when the build host stalled
    /// (C11H-402).
    private let readRows: [Row] = [
        ("panel.list", "workspace_id", [:]),
        ("area.list", "workspace_id", [:]),
        ("area.panels", "pane_id", [:]),
        ("sidebar.state", "workspace_id", [:]),
        ("panel.focus", "surface_id", [:]),
    ]

    private let createRows: [Row] = [
        ("panel.create", "workspace_id", ["type": "terminal"]),
        ("panel.create", "pane_id", ["type": "terminal"]),
        ("area.create", "workspace_id", ["direction": "right"]),
        ("area.create", "surface_id", ["direction": "right"]),
        ("workspace.create", "window_id", [:]),
        ("agent.launch", "workspace_id", ["type": "claude-code", "by": "operator"]),
        ("agent.launch", "pane_id", ["type": "claude-code", "by": "operator"]),
        ("agent.launch", "surface_id", ["type": "claude-code", "by": "operator"]),
        ("browser.open_split", "workspace_id", ["url": "about:blank"]),
        ("browser.open_split", "surface_id", ["url": "about:blank"]),
        ("markdown.open", "workspace_id", ["path": "/tmp/c11-576.md"]),
        ("markdown.open", "surface_id", ["path": "/tmp/c11-576.md"]),
    ]

    private let writeRows: [Row] = [
        ("panel.send_text", "surface_id", ["text": "echo stale"]),
        ("panel.send_text", "workspace_id", ["text": "echo stale"]),
        ("panel.send_key", "surface_id", ["key": "enter"]),
        ("panel.set_metadata", "surface_id", ["metadata": ["title": "stale"]]),
        ("workspace.set_metadata", "workspace_id", ["metadata": ["k": "v"]]),
        ("workspace.rename", "workspace_id", ["title": "stale"]),
        ("panel.trigger_flash", "surface_id", [:]),
        ("flag.raise", "surface_id", ["reason": "stale", "by": "operator"]),
    ]

    private func staleRef(for key: String) -> String {
        switch key {
        case "window_id": return "window:999999"
        case "workspace_id": return "workspace:999999"
        case "pane_id": return "area:999999"
        default: return "panel:999999"
        }
    }

    private struct Snapshot: Equatable {
        let workspaceIDs: [UUID]
        let selected: UUID?
        let panelCounts: [Int]
        let titles: [String]
    }

    private func snapshot(_ manager: WorkspaceManager) -> Snapshot {
        Snapshot(
            workspaceIDs: manager.workspaces.map(\.id),
            selected: manager.selectedWorkspaceId,
            panelCounts: manager.workspaces.map { $0.panels.count },
            titles: manager.workspaces.map(\.title)
        )
    }

    func testStaleRefsUnknownUUIDsIndexesAndNamesFailClosedOnReads() async throws {
        try await assertEveryProbeFailsClosed(readRows)
    }

    func testStaleRefsUnknownUUIDsIndexesAndNamesFailClosedOnCreatesAndLaunches() async throws {
        try await assertEveryProbeFailsClosed(createRows)
    }

    func testStaleRefsUnknownUUIDsIndexesAndNamesFailClosedOnSendsAndWrites() async throws {
        try await assertEveryProbeFailsClosed(writeRows)
    }

    /// A stale ref, an unknown UUID and (for workspaces) an index and a name,
    /// on each row: every probe is refused with not-found and changes nothing.
    private func assertEveryProbeFailsClosed(_ rows: [Row]) async throws {
        let manager = WorkspaceManager()
        let selected = manager.addWorkspace(select: true, autoWelcomeIfNeeded: false)
        _ = manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
        manager.selectWorkspace(selected)
        // A directory that is not on disk: an area probe of agent.launch plans
        // in the selected workspace's directory, and in the home directory that
        // planning ran git and read the user's own project config.
        selected.currentDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-576-absent-\(UUID().uuidString)", isDirectory: true).path
        let controller = TerminalController.makeForTesting()
        controller.setActiveWorkspaceManager(manager)
        // Mint the live refs so a live `workspace:1` is not what we probe.
        for workspace in manager.workspaces {
            _ = controller.workspaceOrdinal(forWorkspaceUUID: workspace.id)
            for panelID in workspace.panels.keys { _ = controller.surfaceOrdinal(forSurfaceUUID: panelID) }
        }
        let before = snapshot(manager)
        for row in rows {
            var values = [staleRef(for: row.key), UUID().uuidString]
            if row.key == "workspace_id" { values += ["7", "scratch"] }
            for value in values {
                var params = row.extra
                params[row.key] = value
                let response = try await call(controller, row.method, params)
                let label = "\(row.method) \(row.key)=\(value): \(response)"
                XCTAssertEqual(response["ok"] as? Bool, false, label)
                // `surface_not_found` is the documented not-found code of the
                // panel metadata and attention methods (references/metadata.md).
                let code = (response["error"] as? [String: Any])?["code"] as? String
                XCTAssertTrue(["not_found", "surface_not_found"].contains(code ?? ""), label)
                XCTAssertNil(response["result"], label)
                XCTAssertEqual(snapshot(manager), before, "mutated: \(label)")
            }
        }
    }

    func testAbsentTargetKeepsDefaultAndLiveRefStillResolves() async throws {
        let manager = WorkspaceManager()
        let workspace = manager.addWorkspace(select: true, autoWelcomeIfNeeded: false)
        let controller = TerminalController.makeForTesting()
        controller.setActiveWorkspaceManager(manager)
        let ordinal = controller.workspaceOrdinal(forWorkspaceUUID: workspace.id)
        for params: [String: Any] in [[:], ["workspace_id": "workspace:\(ordinal)"], ["workspace_id": workspace.id.uuidString]] {
            let response = try await call(controller, "panel.list", params)
            XCTAssertEqual(response["ok"] as? Bool, true, "\(params): \(response)")
            let result = try XCTUnwrap(response["result"] as? [String: Any])
            XCTAssertEqual(result["workspace_id"] as? String, workspace.id.uuidString, "\(params)")
        }
    }

    func testClassifierRejectsOnlyValuesThatNameNothing() {
        let known: Set<String> = ["workspace:3", "panel:4", "area:2"]
        let isKnown: (String) -> Bool = { known.contains($0) }
        XCTAssertNil(SocketPanelRefValidator.unresolvedTarget(params: [:], isKnownHandle: isKnown))
        XCTAssertNil(SocketPanelRefValidator.unresolvedTarget(
            params: ["workspace_id": "workspace:3", "surface_id": UUID().uuidString, "pane_id": "area:2"],
            isKnownHandle: isKnown))
        for (key, value) in [("workspace_id", "workspace:99"), ("surface_id", "panel:99"), ("pane_id", "1"),
                             ("window_id", "main"), ("tab_id", "tab:77"), ("panel_id", " workspace:3")] {
            let target = SocketPanelRefValidator.unresolvedTarget(params: [key: value], isKnownHandle: isKnown)
            XCTAssertEqual(target?.code, "not_found", "\(key)=\(value)")
            XCTAssertEqual(target?.key, key)
        }
        XCTAssertEqual(SocketPanelRefValidator.unresolvedTarget(params: ["workspace_id": ""], isKnownHandle: isKnown)?.code,
                       SocketPanelRefValidator.emptyRefCode)
        XCTAssertEqual(SocketPanelRefValidator.unresolvedTarget(params: ["workspace_id": 3], isKnownHandle: isKnown)?.code,
                       SocketPanelRefValidator.emptyRefCode)
    }
}
