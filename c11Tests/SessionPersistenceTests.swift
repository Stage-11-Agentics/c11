import XCTest
import AppKit
import Darwin

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

final class WindowGeometryPersistenceTests: XCTestCase {
    private final class CountingDefaults: UserDefaults, @unchecked Sendable {
        var geometrySets = 0
        var geometryRemovals = 0

        override func set(_ value: Any?, forKey defaultName: String) {
            // Foundation may implement removeObject through set(nil); count
            // that only in geometryRemovals, not as another data write.
            if value != nil, defaultName == WindowGeometryPersistenceStore.defaultsKey {
                geometrySets += 1
            }
            super.set(value, forKey: defaultName)
        }

        override func removeObject(forKey defaultName: String) {
            if defaultName == WindowGeometryPersistenceStore.defaultsKey {
                geometryRemovals += 1
            }
            super.removeObject(forKey: defaultName)
        }
    }

    private func withDefaults(_ body: (CountingDefaults) throws -> Void) throws {
        let suite = "c11-geometry-test-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(CountingDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    func testRepeatedGeometrySavesOnlyMutateWhenFrameOrDisplayChanges() throws {
        try withDefaults { defaults in
            let frame = SessionRectSnapshot(x: 20, y: 40, width: 1120, height: 840)
            let display = SessionDisplaySnapshot(displayID: 7, frame: frame, visibleFrame: frame)
            for _ in 0..<20 {
                let data = try XCTUnwrap(WindowGeometryPersistenceStore.encodedData(frame: frame, display: display))
                WindowGeometryPersistenceStore.persist(data, defaults: defaults)
            }
            XCTAssertEqual(defaults.geometrySets, 1)
            XCTAssertEqual(WindowGeometryPersistenceStore.load(defaults: defaults)?.frame, frame)
            XCTAssertEqual(WindowGeometryPersistenceStore.load(defaults: defaults)?.display?.displayID, 7)

            let movedFrame = SessionRectSnapshot(x: 21, y: 40, width: 1120, height: 840)
            let movedData = try XCTUnwrap(WindowGeometryPersistenceStore.encodedData(frame: movedFrame, display: display))
            WindowGeometryPersistenceStore.persist(movedData, defaults: defaults)
            WindowGeometryPersistenceStore.persist(movedData, defaults: defaults)
            XCTAssertEqual(defaults.geometrySets, 2)
            XCTAssertEqual(WindowGeometryPersistenceStore.load(defaults: defaults)?.frame, movedFrame)

            var changedDisplay = display
            changedDisplay.displayID = 8
            let changedData = try XCTUnwrap(WindowGeometryPersistenceStore.encodedData(frame: movedFrame, display: changedDisplay))
            WindowGeometryPersistenceStore.persist(changedData, defaults: defaults)
            WindowGeometryPersistenceStore.persist(changedData, defaults: defaults)
            XCTAssertEqual(defaults.geometrySets, 3)
            XCTAssertEqual(WindowGeometryPersistenceStore.load(defaults: defaults)?.display?.displayID, 8)
            XCTAssertEqual(defaults.geometryRemovals, 0)
        }
    }

    func testLegacyGeometryNormalizesOnceAndUsesExistingKeyAndPayload() throws {
        try withDefaults { defaults in
            let key = "cmux.session.lastWindowGeometry.v1"
            let legacy = Data(#"{"frame":{"y":40,"x":20,"width":1120,"height":840}}"#.utf8)
            defaults.set(legacy, forKey: key)
            let loaded = try XCTUnwrap(WindowGeometryPersistenceStore.load(defaults: defaults))
            XCTAssertNil(loaded.display)
            let stable = try XCTUnwrap(WindowGeometryPersistenceStore.encodedData(frame: loaded.frame, display: loaded.display))
            XCTAssertEqual(String(decoding: stable, as: UTF8.self), #"{"frame":{"height":840,"width":1120,"x":20,"y":40}}"#)
            WindowGeometryPersistenceStore.persist(stable, defaults: defaults)
            WindowGeometryPersistenceStore.persist(stable, defaults: defaults)
            XCTAssertEqual(defaults.geometrySets, 2, "One seed write and one normalization")
            XCTAssertEqual(defaults.data(forKey: key), stable)

            // A later external defaults change must not be hidden by a cache.
            defaults.set(legacy, forKey: key)
            WindowGeometryPersistenceStore.persist(stable, defaults: defaults)
            XCTAssertEqual(defaults.geometrySets, 4)
            XCTAssertEqual(defaults.data(forKey: key), stable)
        }
    }

    func testGeometryRemovalOnlyMutatesAnExistingKey() throws {
        try withDefaults { defaults in
            WindowGeometryPersistenceStore.persist(nil, defaults: defaults)
            XCTAssertEqual(defaults.geometryRemovals, 0)
            let frame = SessionRectSnapshot(x: 20, y: 40, width: 1120, height: 840)
            let data = try XCTUnwrap(WindowGeometryPersistenceStore.encodedData(frame: frame, display: nil))
            WindowGeometryPersistenceStore.persist(data, defaults: defaults)
            WindowGeometryPersistenceStore.persist(nil, defaults: defaults)
            WindowGeometryPersistenceStore.persist(nil, defaults: defaults)
            XCTAssertEqual(defaults.geometrySets, 1)
            XCTAssertEqual(defaults.geometryRemovals, 1)
            XCTAssertNil(defaults.object(forKey: WindowGeometryPersistenceStore.defaultsKey))
        }
    }
}

final class SidebarTilesPolicyTests: XCTestCase {
    func testColumnsUseEffectiveWidthAndScale() {
        for (width, count) in [(200.0, 1), (323, 1), (324, 2), (400, 2), (485, 2), (486, 3), (600, 3), (620, 3)] {
            XCTAssertEqual(SidebarLayoutPolicy.columns(width: width), count)
        }
        XCTAssertEqual(SidebarLayoutPolicy.columns(width: 400, scale: 1.25), 1)
        XCTAssertEqual(SidebarLayoutPolicy.columns(width: 405, scale: 1.25), 2)
        XCTAssertEqual(SidebarLayoutPolicy.columns(width: .nan), 1)
        XCTAssertEqual(SidebarLayoutPolicy.columns(width: 400, scale: .infinity), 2)
    }

    func testWindowCapAndDesiredWidthRecovery() {
        XCTAssertEqual(SidebarLayoutPolicy.effectiveWidth(400, windowWidth: 1200), 400)
        XCTAssertEqual(SidebarLayoutPolicy.effectiveWidth(400, windowWidth: 1050), 350)
        XCTAssertEqual(SidebarLayoutPolicy.columns(width: SidebarLayoutPolicy.effectiveWidth(400, windowWidth: 971)), 1)
        XCTAssertEqual(SidebarLayoutPolicy.columns(width: SidebarLayoutPolicy.effectiveWidth(400, windowWidth: 972)), 2)
        XCTAssertEqual(SidebarLayoutPolicy.effectiveWidth(900, windowWidth: 3000), 620)
        XCTAssertEqual(SidebarLayoutPolicy.effectiveWidth(.nan, windowWidth: 1200), 200)
        XCTAssertFalse(SidebarLayoutPolicy.showsTiles(width: SidebarLayoutPolicy.effectiveWidth(486, windowWidth: 900)))
        XCTAssertTrue(SidebarLayoutPolicy.showsTiles(width: SidebarLayoutPolicy.effectiveWidth(486, windowWidth: 1800)))
    }

    func testTitlebarButtonCyclesHiddenThroughThreeColumns() {
        let state = SidebarState(isVisible: false, persistedWidth: 260)
        var seen: [Int] = []
        for _ in 0..<5 {
            state.cycleColumns(windowWidth: 2400, scale: 1)
            seen.append(state.shownColumns(windowWidth: 2400, scale: 1))
        }
        XCTAssertEqual(seen, [1, 2, 3, 0, 1])
        // A dragged one-column width survives the hidden → 1 step.
        XCTAssertEqual(SidebarState(isVisible: false, persistedWidth: 260).show(columns: 1, windowWidth: 2400, scale: 1), 1)
        XCTAssertEqual(SidebarLayoutPolicy.requestedWidth(forColumns: 1, current: 260, windowWidth: 2400, scale: 1), 260)
        XCTAssertEqual(SidebarLayoutPolicy.requestedWidth(forColumns: 1, current: 400, windowWidth: 2400, scale: 1), 200)
        XCTAssertEqual(SidebarLayoutPolicy.requestedWidth(forColumns: 3, current: 200, windowWidth: 2400, scale: 1), 486)
    }

    func testColumnChoicesTheWindowCannotFitAreSkipped() {
        // A 1200 pt window caps the sidebar at 400 pt: two columns, never three.
        XCTAssertNil(SidebarLayoutPolicy.requestedWidth(forColumns: 3, current: 200, windowWidth: 1200, scale: 1))
        let state = SidebarState(isVisible: true, persistedWidth: 324)
        state.cycleColumns(windowWidth: 1200, scale: 1)
        XCTAssertFalse(state.isVisible)
        // The menu's 3 Columns falls back to the most that fit.
        XCTAssertEqual(state.show(columns: 3, windowWidth: 1200, scale: 1), 2)
        XCTAssertTrue(state.isVisible)
        // At 1.6x chrome scale three columns would need 778 pt, past the 620 pt maximum.
        XCTAssertNil(SidebarLayoutPolicy.requestedWidth(forColumns: 3, current: 200, windowWidth: 3000, scale: 1.6))
        // At the Large chrome scale (1.25x) three columns need 608 pt, inside it (C11H-199).
        XCTAssertEqual(SidebarLayoutPolicy.requestedWidth(forColumns: 3, current: 200, windowWidth: 2560, scale: 1.25), 608)
        // A 486 pt request shows two columns here but three once the window widens;
        // picking 2 Columns writes a width that stays at two.
        XCTAssertEqual(SidebarLayoutPolicy.requestedWidth(forColumns: 2, current: 486, windowWidth: 1200, scale: 1), 324)
        // Stored widths respect the 180 pt minimum even at a tiny chrome scale.
        XCTAssertEqual(SidebarLayoutPolicy.requestedWidth(forColumns: 2, current: 400, windowWidth: 2400, scale: 0.5), 180)
        XCTAssertEqual(SidebarLayoutPolicy.nextColumnChoice(after: 2) { $0 < 3 }, 0)
        XCTAssertEqual(SidebarLayoutPolicy.nextColumnChoice(after: 0) { _ in true }, 1)
    }

    func testWidthAloneSwitchesToTilesAtTheTwoColumnEdge() {
        // Below, at and above the edge where two 162 pt columns fit.
        for (width, tiles) in [(180.0, false), (299, false), (300, false), (323.9, false),
                               (324, true), (324.1, true), (400, true), (600, true)] {
            XCTAssertEqual(SidebarLayoutPolicy.showsTiles(width: width), tiles, "width \(width)")
        }
        XCTAssertFalse(SidebarLayoutPolicy.showsTiles(width: 404.9, scale: 1.25))
        XCTAssertTrue(SidebarLayoutPolicy.showsTiles(width: 405, scale: 1.25))
        // Every chrome scale can reach Tiles inside the 620 pt maximum, with room to spare.
        for scale in [0.5, 0.85, 1, 1.25, 1.55, 1.6, 2, 3] {
            XCTAssertTrue(SidebarLayoutPolicy.showsTiles(width: 520, scale: scale), "scale \(scale)")
        }
        XCTAssertLessThanOrEqual(2 * SidebarLayoutPolicy.tileColumnWidth * SidebarLayoutPolicy.maximumTileScale,
                                 SessionPersistencePolicy.maximumSidebarWidth - 80)
        XCTAssertFalse(SidebarLayoutPolicy.showsTiles(width: .nan))
    }

    func testOldSidebarSnapshotDefaultsToCards() throws {
        let old = Data(#"{"isVisible":true,"selection":"tabs","width":238}"#.utf8)
        let decoded = try JSONDecoder().decode(SessionSidebarSnapshot.self, from: old)
        XCTAssertEqual(decoded.width, 238)
        XCTAssertFalse(SidebarLayoutPolicy.showsTiles(width: try XCTUnwrap(decoded.width)))
    }

    func testOldDoubleWideSnapshotLoadsByWidthAndDropsTheMode() throws {
        // 1.7.0 sessions stored a per-window mode; width now decides, and the old keys are not written back.
        let tiles = Data(#"{"isVisible":true,"selection":"tabs","width":486,"doubleWide":true,"singleWideWidth":238}"#.utf8)
        let narrowedTiles = Data(#"{"isVisible":true,"selection":"tabs","width":220,"doubleWide":true,"singleWideWidth":238}"#.utf8)
        let decoded = try [tiles, narrowedTiles].map { try JSONDecoder().decode(SessionSidebarSnapshot.self, from: $0) }
        XCTAssertEqual(decoded.map(\.width), [486, 220])
        XCTAssertEqual(decoded.map { SidebarLayoutPolicy.showsTiles(width: $0.width ?? 0) }, [true, false])
        let reencoded = try XCTUnwrap(String(data: JSONEncoder().encode(decoded[0]), encoding: .utf8))
        XCTAssertFalse(reencoded.contains("doubleWide"), reencoded)
        XCTAssertFalse(reencoded.contains("singleWideWidth"), reencoded)
    }
}

final class SessionPersistenceTests: XCTestCase {
    @MainActor
    func testWorkspaceSessionSnapshotRestoresMarkdownPanel() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-session-markdown-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let markdownURL = root.appendingPathComponent("note.md")
        try "# hello\n".write(to: markdownURL, atomically: true, encoding: .utf8)

        let workspace = Workspace()
        let paneId = try XCTUnwrap(workspace.bonsplitController.allPaneIds.first)
        let panel = try XCTUnwrap(
            workspace.newMarkdownPanel(
                inPane: paneId,
                filePath: markdownURL.path,
                focus: true
            )
        )
        workspace.setCustomTitle("Docs")
        workspace.setPanelCustomTitle(panelId: panel.id, title: "Readme")

        let snapshot = workspace.sessionSnapshot(includeScrollback: false)

        let restored = Workspace()
        restored.restoreSessionSnapshot(snapshot)

        let restoredPanelId = try XCTUnwrap(restored.focusedPanelId)
        let restoredPanel = try XCTUnwrap(restored.markdownPanel(for: restoredPanelId))
        XCTAssertEqual(restoredPanel.filePath, markdownURL.path)
        XCTAssertEqual(restored.customTitle, "Docs")
        XCTAssertEqual(restored.panelTitle(panelId: restoredPanelId), "Readme")
    }

    func testRepairedDuplicateRecordsStayUniqueAfterSaveAndLoad() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-duplicate-persistence-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("session.json")
        var app = makeSnapshot(version: SessionSnapshotSchema.currentVersion)
        var workspace = app.windows[0].workspaceManager.workspaces[0]
        let id = UUID()
        let panel = SessionPanelSnapshot(
            id: id, type: .terminal, title: "Synthetic", customTitle: nil,
            directory: "/tmp", isPinned: false, isManuallyUnread: false,
            gitBranch: nil, listeningPorts: [], ttyName: nil, terminal: nil,
            browser: nil, markdown: nil, metadata: nil, metadataSources: nil
        )
        workspace.panels = [panel, panel]
        workspace.layout = .pane(SessionAreaLayoutSnapshot(panelIds: [id, id], selectedPanelId: id))
        app.windows[0].workspaceManager.workspaces[0] = workspace
        XCTAssertTrue(SessionPersistenceStore.save(app, fileURL: url))
        var loaded = try XCTUnwrap(SessionPersistenceStore.load(fileURL: url))
        let repaired = SessionRestoreNormalization.normalize(loaded.windows[0].workspaceManager.workspaces[0])
        XCTAssertEqual(repaired.drops.count, 2)
        loaded.windows[0].workspaceManager.workspaces[0] = repaired.snapshot
        XCTAssertTrue(SessionPersistenceStore.save(loaded, fileURL: url))
        let reloaded = try XCTUnwrap(SessionPersistenceStore.load(fileURL: url))
        let second = SessionRestoreNormalization.normalize(reloaded.windows[0].workspaceManager.workspaces[0])
        XCTAssertTrue(second.drops.isEmpty)
        XCTAssertEqual(second.snapshot.panels.map(\.id), [id])
    }

    func testAutosaveHoldbackUsesNormalizedDistinctIdentities() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-normalized-holdback-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let duplicateURL = root.appendingPathComponent("duplicates.json")
        var duplicateSnapshot = makeSnapshot(version: SessionSnapshotSchema.currentVersion)
        var duplicateWorkspace = duplicateSnapshot.windows[0].workspaceManager.workspaces[0]
        let duplicateID = UUID()
        let duplicatePanel = SessionPanelSnapshot(
            id: duplicateID, type: .terminal, title: "Synthetic", customTitle: nil,
            directory: "/tmp", isPinned: false, isManuallyUnread: false,
            gitBranch: nil, listeningPorts: [], ttyName: nil, terminal: nil,
            browser: nil, markdown: nil, metadata: nil, metadataSources: nil
        )
        duplicateWorkspace.panels = [duplicatePanel, duplicatePanel]
        duplicateWorkspace.layout = .pane(SessionAreaLayoutSnapshot(
            panelIds: [duplicateID, duplicateID], selectedPanelId: duplicateID
        ))
        duplicateSnapshot.windows[0].workspaceManager.workspaces[0] = duplicateWorkspace
        XCTAssertTrue(SessionPersistenceStore.save(duplicateSnapshot, fileURL: duplicateURL))

        let duplicateNow = Date()
        try FileManager.default.setAttributes(
            [.modificationDate: duplicateNow.addingTimeInterval(-60)],
            ofItemAtPath: duplicateURL.path
        )
        var repaired = try XCTUnwrap(SessionPersistenceStore.load(fileURL: duplicateURL))
        let repairedWorkspace = SessionRestoreNormalization.normalize(
            repaired.windows[0].workspaceManager.workspaces[0]
        )
        XCTAssertEqual(repairedWorkspace.drops.count, 2)
        repaired.windows[0].workspaceManager.workspaces[0] = repairedWorkspace.snapshot
        XCTAssertTrue(SessionPersistenceStore.save(repaired, fileURL: duplicateURL, now: duplicateNow))

        let repairedOnDisk = try XCTUnwrap(SessionPersistenceStore.load(fileURL: duplicateURL))
        XCTAssertEqual(repairedOnDisk.windows[0].workspaceManager.workspaces[0].panels.map(\.id), [duplicateID])

        let closedURL = root.appendingPathComponent("closed-panel.json")
        let richerSnapshot = makeSnapshotWithShape(workspaceCount: 1, surfacesPerWorkspace: 2, titlePrefix: "Rich")
        XCTAssertTrue(SessionPersistenceStore.save(richerSnapshot, fileURL: closedURL))
        let closeNow = Date()
        try FileManager.default.setAttributes(
            [.modificationDate: closeNow.addingTimeInterval(-60)],
            ofItemAtPath: closedURL.path
        )
        var closedSnapshot = richerSnapshot
        var closedWorkspace = closedSnapshot.windows[0].workspaceManager.workspaces[0]
        let survivorID = try XCTUnwrap(closedWorkspace.panels.first?.id)
        closedWorkspace.panels.removeLast()
        closedWorkspace.focusedPanelId = survivorID
        closedWorkspace.layout = .pane(SessionAreaLayoutSnapshot(
            panelIds: [survivorID], selectedPanelId: survivorID
        ))
        closedSnapshot.windows[0].workspaceManager.workspaces[0] = closedWorkspace
        XCTAssertTrue(SessionPersistenceStore.save(closedSnapshot, fileURL: closedURL, now: closeNow))

        let heldBack = try XCTUnwrap(SessionPersistenceStore.load(fileURL: closedURL))
        XCTAssertEqual(
            heldBack.windows[0].workspaceManager.workspaces[0].panels.map(\.id),
            richerSnapshot.windows[0].workspaceManager.workspaces[0].panels.map(\.id)
        )
    }

    func testSaveAndLoadRoundTripWithCustomSnapshotPath() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-session-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshotURL = tempDir.appendingPathComponent("session.json", isDirectory: false)
        let snapshot = makeSnapshot(version: SessionSnapshotSchema.currentVersion)

        XCTAssertTrue(SessionPersistenceStore.save(snapshot, fileURL: snapshotURL))

        let loaded = SessionPersistenceStore.load(fileURL: snapshotURL)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(loaded?.version, SessionSnapshotSchema.currentVersion)
        XCTAssertEqual(loaded?.windows.count, 1)
        XCTAssertEqual(loaded?.windows.first?.sidebar.selection, .tabs)
        let frame = try XCTUnwrap(loaded?.windows.first?.frame)
        XCTAssertEqual(frame.x, 10, accuracy: 0.001)
        XCTAssertEqual(frame.y, 20, accuracy: 0.001)
        XCTAssertEqual(frame.width, 900, accuracy: 0.001)
        XCTAssertEqual(frame.height, 700, accuracy: 0.001)
        XCTAssertEqual(loaded?.windows.first?.display?.displayID, 42)
        let visibleFrame = try XCTUnwrap(loaded?.windows.first?.display?.visibleFrame)
        XCTAssertEqual(visibleFrame.y, 25, accuracy: 0.001)
    }

    func testDelayedDurableSnapshotWriteCompletesBeforeCleanPromotionEligibility() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-delayed-durable-write-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let snapshotURL = tempDir.appendingPathComponent("session.json")
        let snapshot = makeSnapshot(version: SessionSnapshotSchema.currentVersion)

        XCTAssertFalse(CleanPersistencePromotionPolicy.allowsPromotion(
            resolutionCompleted: true,
            finalStoreReadCompleted: true,
            durableSnapshotWriteCompleted: false
        ))
        let outcome: BoundedLifecycleOutcome<Bool> = BoundedLifecycleWait.run(timeout: 1.0) {
            try await Task.sleep(nanoseconds: 20_000_000)
            return SessionPersistenceStore.save(snapshot, fileURL: snapshotURL)
        }
        guard case .completed(let persisted) = outcome else {
            return XCTFail("delayed durable write should finish within budget")
        }
        XCTAssertTrue(persisted)
        XCTAssertNotNil(SessionPersistenceStore.load(fileURL: snapshotURL))
        XCTAssertTrue(CleanPersistencePromotionPolicy.allowsPromotion(
            resolutionCompleted: true,
            finalStoreReadCompleted: true,
            durableSnapshotWriteCompleted: persisted
        ))
    }

    func testTimedOutDurableSnapshotWriteIsNotCleanPromotionEligible() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-timeout-durable-write-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let snapshotURL = tempDir.appendingPathComponent("session.json")
        let snapshot = makeSnapshot(version: SessionSnapshotSchema.currentVersion)

        let outcome: BoundedLifecycleOutcome<Bool> = BoundedLifecycleWait.run(timeout: 0.005) {
            try await Task.sleep(nanoseconds: 100_000_000)
            return SessionPersistenceStore.save(snapshot, fileURL: snapshotURL)
        }
        guard case .timedOut = outcome else {
            return XCTFail("late durable write must report timeout")
        }
        XCTAssertFalse(CleanPersistencePromotionPolicy.allowsPromotion(
            resolutionCompleted: true,
            finalStoreReadCompleted: true,
            durableSnapshotWriteCompleted: false
        ))
        // Let the detached fixture operation finish before removing its temp
        // directory. Its late file is intentionally irrelevant: the caller
        // already observed timeout and therefore never promotes clean.
        Thread.sleep(forTimeInterval: 0.15)
    }

    func testSaveAndLoadRoundTripPreservesWorkspaceCustomColor() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-session-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshotURL = tempDir.appendingPathComponent("session.json", isDirectory: false)
        var snapshot = makeSnapshot(version: SessionSnapshotSchema.currentVersion)
        snapshot.windows[0].workspaceManager.workspaces[0].customColor = "#C0392B"

        XCTAssertTrue(SessionPersistenceStore.save(snapshot, fileURL: snapshotURL))

        let loaded = SessionPersistenceStore.load(fileURL: snapshotURL)
        XCTAssertEqual(
            loaded?.windows.first?.workspaceManager.workspaces.first?.customColor,
            "#C0392B"
        )
    }

    func testSaveSkipsRewritingIdenticalSnapshotData() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-session-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshotURL = tempDir.appendingPathComponent("session.json", isDirectory: false)
        let snapshot = makeSnapshot(version: SessionSnapshotSchema.currentVersion)

        XCTAssertTrue(SessionPersistenceStore.save(snapshot, fileURL: snapshotURL))
        let firstFileNumber = try fileNumber(for: snapshotURL)

        XCTAssertTrue(SessionPersistenceStore.save(snapshot, fileURL: snapshotURL))
        let secondFileNumber = try fileNumber(for: snapshotURL)

        XCTAssertEqual(
            secondFileNumber,
            firstFileNumber,
            "Saving identical session data should not replace the snapshot file"
        )
    }

    func testPoorerAutosaveKeepsRicherSnapshotDuringFiveMinuteHoldback() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-poorer-snapshot-holdback-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshotURL = tempDir.appendingPathComponent("session.json")
        let rich = makeSnapshotWithShape(workspaceCount: 1, surfacesPerWorkspace: 2, titlePrefix: "Rich")
        let poor = makeSnapshotWithShape(workspaceCount: 1, surfacesPerWorkspace: 1, titlePrefix: "Partial")
        XCTAssertTrue(SessionPersistenceStore.save(rich, fileURL: snapshotURL))
        let liveBytes = try Data(contentsOf: snapshotURL)

        let now = Date()
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-60)],
            ofItemAtPath: snapshotURL.path
        )
        XCTAssertTrue(SessionPersistenceStore.save(poor, fileURL: snapshotURL, now: now))

        XCTAssertEqual(try Data(contentsOf: snapshotURL), liveBytes)
        let loaded = try XCTUnwrap(SessionPersistenceStore.load(fileURL: snapshotURL))
        XCTAssertEqual(loaded.windows[0].workspaceManager.workspaces.count, 1)
        XCTAssertEqual(loaded.windows[0].workspaceManager.workspaces[0].panels.count, 2)
    }

    func testPoorerAutosaveWithFewerWorkspacesKeepsRicherSnapshot() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-poorer-workspace-holdback-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshotURL = tempDir.appendingPathComponent("session.json")
        let rich = makeSnapshotWithShape(workspaceCount: 2, surfacesPerWorkspace: 0, titlePrefix: "Rich")
        let poor = makeSnapshotWithShape(workspaceCount: 1, surfacesPerWorkspace: 0, titlePrefix: "Partial")
        XCTAssertTrue(SessionPersistenceStore.save(rich, fileURL: snapshotURL))
        let liveBytes = try Data(contentsOf: snapshotURL)
        let now = Date()
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-60)],
            ofItemAtPath: snapshotURL.path
        )

        XCTAssertTrue(SessionPersistenceStore.save(poor, fileURL: snapshotURL, now: now))

        XCTAssertEqual(try Data(contentsOf: snapshotURL), liveBytes)
        let loaded = try XCTUnwrap(SessionPersistenceStore.load(fileURL: snapshotURL))
        XCTAssertEqual(loaded.windows[0].workspaceManager.workspaces.count, 2)
    }

    func testPoorerAutosaveCanReplaceSnapshotAfterFiveMinutes() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-poorer-snapshot-expiry-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshotURL = tempDir.appendingPathComponent("session.json")
        let rich = makeSnapshotWithShape(workspaceCount: 2, surfacesPerWorkspace: 1, titlePrefix: "Rich")
        let poor = makeSnapshotWithShape(workspaceCount: 1, surfacesPerWorkspace: 0, titlePrefix: "Partial")
        XCTAssertTrue(SessionPersistenceStore.save(rich, fileURL: snapshotURL))
        let now = Date()
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-SessionPersistenceStore.poorerSnapshotHoldbackInterval - 1)],
            ofItemAtPath: snapshotURL.path
        )

        XCTAssertTrue(SessionPersistenceStore.save(poor, fileURL: snapshotURL, now: now))

        let loaded = try XCTUnwrap(SessionPersistenceStore.load(fileURL: snapshotURL))
        XCTAssertEqual(loaded.windows[0].workspaceManager.workspaces.count, 1)
        XCTAssertTrue(loaded.windows[0].workspaceManager.workspaces[0].panels.isEmpty)
    }

    func testExplicitAndCleanShutdownSavesOverridePoorerSnapshotHoldback() throws {
        for purpose in [SessionPersistenceStore.SavePurpose.operatorRequested, .cleanShutdown] {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("c11-poorer-snapshot-override-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let snapshotURL = tempDir.appendingPathComponent("session.json")
            let rich = makeSnapshotWithShape(workspaceCount: 2, surfacesPerWorkspace: 1, titlePrefix: "Rich")
            let poor = makeSnapshotWithShape(workspaceCount: 1, surfacesPerWorkspace: 0, titlePrefix: "Intentional")
            XCTAssertTrue(SessionPersistenceStore.save(rich, fileURL: snapshotURL))
            let now = Date()
            try FileManager.default.setAttributes(
                [.modificationDate: now.addingTimeInterval(-60)],
                ofItemAtPath: snapshotURL.path
            )

            XCTAssertTrue(SessionPersistenceStore.save(poor, fileURL: snapshotURL, purpose: purpose, now: now))

            let loaded = try XCTUnwrap(SessionPersistenceStore.load(fileURL: snapshotURL))
            XCTAssertEqual(loaded.windows[0].workspaceManager.workspaces.count, 1)
            XCTAssertTrue(loaded.windows[0].workspaceManager.workspaces[0].panels.isEmpty)
        }
    }

    func testSelectedHistoryArchiveRestoresThroughStartupLoadAndRejectsOutsidePaths() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-session-history-restore-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshotURL = tempDir.appendingPathComponent("session.json")
        var archived = makeSnapshotWithShape(workspaceCount: 1, surfacesPerWorkspace: 0, titlePrefix: "Archived")
        archived.windows[0].workspaceManager.workspaces[0].customTitle = "Archived workspace"
        var current = makeSnapshotWithShape(workspaceCount: 1, surfacesPerWorkspace: 0, titlePrefix: "Current")
        current.windows[0].workspaceManager.workspaces[0].customTitle = "Current workspace"
        try JSONEncoder().encode(archived).write(to: snapshotURL)
        XCTAssertTrue(SessionPersistenceStore.save(current, fileURL: snapshotURL, purpose: .cleanShutdown))

        let historyURL = try XCTUnwrap(SessionPersistenceStore.historyFileURLs(for: snapshotURL).first)
        let selectedPath = SessionPersistenceStore.startupHistoryRestoreURL(environment: [
            SessionPersistenceStore.historyRestoreEnvironmentKey: historyURL.path
        ])
        XCTAssertEqual(selectedPath, historyURL.standardizedFileURL)
        let loaded = try XCTUnwrap(SessionPersistenceStore.load(
            fileURL: snapshotURL,
            historyFileURL: selectedPath
        ))

        let prepared = SessionRestoreNormalization.prepareStartupSnapshot(loaded)
        XCTAssertEqual(prepared.windows[0].workspaceManager.workspaces.count, 1)
        XCTAssertEqual(
            prepared.windows[0].workspaceManager.workspaces[0].customTitle,
            "Archived workspace"
        )

        let outsideURL = tempDir.appendingPathComponent(historyURL.lastPathComponent)
        try Data(contentsOf: historyURL).write(to: outsideURL)
        XCTAssertNil(SessionPersistenceStore.loadHistorySnapshot(from: outsideURL, forSnapshot: snapshotURL))
    }

    /// C11-711: on a Mac that adopted the earlier line's state the state root
    /// is a link, so the folder listing reports the archives under the real
    /// folder's name. The archive the operator names under the state root's own
    /// name is still the one restored.
    func testSelectedHistoryArchiveRestoresWhenTheStateRootIsTheAdoptionLink() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-session-history-adopted-\(UUID())", isDirectory: true)
        let earlier = tempDir.appendingPathComponent(C11Identity.Legacy.stateDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let stateRoot = tempDir.appendingPathComponent(C11Identity.stateDirectoryName, isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: stateRoot.path,
                                                   withDestinationPath: C11Identity.Legacy.stateDirectoryName)

        let snapshotURL = stateRoot.appendingPathComponent("session.json")
        var archived = makeSnapshotWithShape(workspaceCount: 1, surfacesPerWorkspace: 0, titlePrefix: "Archived")
        archived.windows[0].workspaceManager.workspaces[0].customTitle = "Archived workspace"
        var current = makeSnapshotWithShape(workspaceCount: 1, surfacesPerWorkspace: 0, titlePrefix: "Current")
        current.windows[0].workspaceManager.workspaces[0].customTitle = "Current workspace"
        try JSONEncoder().encode(archived).write(to: snapshotURL)
        XCTAssertTrue(SessionPersistenceStore.save(current, fileURL: snapshotURL, purpose: .cleanShutdown))

        let listed = try XCTUnwrap(SessionPersistenceStore.historyFileURLs(for: snapshotURL).first)
        let named = SessionPersistenceStore.historyDirectoryURL(for: snapshotURL)
            .appendingPathComponent(listed.lastPathComponent)
        let loaded = try XCTUnwrap(SessionPersistenceStore.load(
            fileURL: snapshotURL,
            historyFileURL: SessionPersistenceStore.startupHistoryRestoreURL(environment: [
                SessionPersistenceStore.historyRestoreEnvironmentKey: named.path
            ])
        ))
        XCTAssertEqual(loaded.windows[0].workspaceManager.workspaces[0].customTitle, "Archived workspace")

        let outsideURL = tempDir.appendingPathComponent(listed.lastPathComponent)
        try Data(contentsOf: listed).write(to: outsideURL)
        XCTAssertNil(SessionPersistenceStore.loadHistorySnapshot(from: outsideURL, forSnapshot: snapshotURL))
    }

    func testSessionPanelSnapshotCustomColorRoundTrip() throws {
        let panelId = UUID()
        let snapshot = SessionPanelSnapshot(
            id: panelId,
            type: .terminal,
            title: nil,
            customTitle: nil,
            customColor: "#C0392B",
            directory: nil,
            isPinned: false,
            isManuallyUnread: false,
            gitBranch: nil,
            listeningPorts: [],
            ttyName: nil,
            terminal: nil,
            browser: nil,
            markdown: nil,
            metadata: nil,
            metadataSources: nil
        )

        let encoded = try JSONEncoder().encode(snapshot)
        let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(json.contains("\"customColor\""))
        XCTAssertTrue(json.contains("#C0392B"))

        let decoded = try JSONDecoder().decode(SessionPanelSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.customColor, "#C0392B")
        XCTAssertEqual(decoded.id, panelId)
    }

    func testSessionPanelSnapshotCustomColorOmittedWhenNil() throws {
        let snapshot = SessionPanelSnapshot(
            id: UUID(),
            type: .terminal,
            title: nil,
            customTitle: nil,
            customColor: nil,
            directory: nil,
            isPinned: false,
            isManuallyUnread: false,
            gitBranch: nil,
            listeningPorts: [],
            ttyName: nil,
            terminal: nil,
            browser: nil,
            markdown: nil,
            metadata: nil,
            metadataSources: nil
        )

        let encoded = try JSONEncoder().encode(snapshot)
        let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertFalse(
            json.contains("\"customColor\""),
            "Nil customColor should not bloat snapshots — JSONEncoder omits the key"
        )

        let decoded = try JSONDecoder().decode(SessionPanelSnapshot.self, from: encoded)
        XCTAssertNil(decoded.customColor)
    }

    func testSessionPanelSnapshotDecodesLegacyJSONWithoutCustomColor() throws {
        let panelId = UUID()
        // Hand-rolled legacy JSON without the customColor field; mirrors a
        // pre-C11-10 snapshot. Must decode with customColor == nil.
        let legacyJSON = """
        {
          "id": "\(panelId.uuidString)",
          "type": "terminal",
          "isPinned": false,
          "isManuallyUnread": false,
          "listeningPorts": []
        }
        """
        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let decoded = try JSONDecoder().decode(SessionPanelSnapshot.self, from: data)

        XCTAssertEqual(decoded.id, panelId)
        XCTAssertNil(decoded.customColor)
        XCTAssertNil(decoded.customTitle)
    }

    // MARK: - C11-164 (RES-2): lastActivityAt persistence

    /// A NON-NIL activity floor must survive save→load. This specifically
    /// guards the `CodingKeys` trap: `SessionPanelSnapshot` has an explicit
    /// `CodingKeys` enum, so a new field absent from it would compile and
    /// decode-tolerate yet silently never encode (a persistence no-op a naive
    /// nil-on-both-sides test would pass). Asserting the JSON key is present
    /// AND a real value round-trips catches that.
    func testSessionPanelSnapshotLastActivityAtRoundTrip() throws {
        let panelId = UUID()
        let floor = Date(timeIntervalSince1970: 1_700_000_123)
        var snapshot = SessionPanelSnapshot(
            id: panelId, type: .terminal, title: nil, customTitle: nil,
            customColor: nil, directory: nil, isPinned: false, isManuallyUnread: false,
            gitBranch: nil, listeningPorts: [], ttyName: nil, terminal: nil,
            browser: nil, markdown: nil, metadata: nil, metadataSources: nil
        )
        snapshot.lastActivityAt = floor

        let encoded = try JSONEncoder().encode(snapshot)
        let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(json.contains("\"last_activity_at\""),
                      "lastActivityAt must be in CodingKeys or it silently never encodes")

        let decoded = try JSONDecoder().decode(SessionPanelSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.lastActivityAt, floor)
    }

    /// Pre-C11-164 snapshots have no `last_activity_at` key; they must decode
    /// with `lastActivityAt == nil` (no floor, prior behaviour) — not throw.
    func testSessionPanelSnapshotDecodesLegacyJSONWithoutLastActivity() throws {
        let panelId = UUID()
        let legacyJSON = """
        {
          "id": "\(panelId.uuidString)",
          "type": "terminal",
          "isPinned": false,
          "isManuallyUnread": false,
          "listeningPorts": []
        }
        """
        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let decoded = try JSONDecoder().decode(SessionPanelSnapshot.self, from: data)
        XCTAssertEqual(decoded.id, panelId)
        XCTAssertNil(decoded.lastActivityAt)
    }

    func testSessionPanelSnapshotLogicalCreationRoundTrip() throws {
        let createdAt = Date(timeIntervalSince1970: 1_700_000_456)
        let snapshot = SessionPanelSnapshot(
            id: UUID(),
            createdAt: createdAt,
            type: .browser,
            title: nil,
            customTitle: nil,
            customColor: nil,
            directory: nil,
            isPinned: false,
            isManuallyUnread: false,
            gitBranch: nil,
            listeningPorts: [],
            ttyName: nil,
            terminal: nil,
            browser: nil,
            markdown: nil,
            metadata: nil,
            metadataSources: nil
        )

        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(SessionPanelSnapshot.self, from: encoded)
        XCTAssertEqual(decoded.createdAt, createdAt)
    }

    func testSessionPanelSnapshotLegacyCreationIsNotInvented() throws {
        let panelId = UUID()
        let legacyJSON = """
        {
          "id": "\(panelId.uuidString)",
          "type": "markdown",
          "isPinned": false,
          "isManuallyUnread": false,
          "listeningPorts": []
        }
        """

        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let decoded = try JSONDecoder().decode(SessionPanelSnapshot.self, from: data)
        XCTAssertNil(decoded.createdAt)
    }

    func testWorkspaceCustomColorDecodeSupportsMissingLegacyField() throws {
        var snapshot = makeSnapshot(version: SessionSnapshotSchema.currentVersion)
        snapshot.windows[0].workspaceManager.workspaces[0].customColor = nil

        let encoder = JSONEncoder()
        let data = try encoder.encode(snapshot)
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("\"customColor\""))

        let decoded = try JSONDecoder().decode(AppSessionSnapshot.self, from: data)
        XCTAssertNil(decoded.windows.first?.workspaceManager.workspaces.first?.customColor)
    }

    func testLoadRejectsSchemaVersionMismatch() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-session-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshotURL = tempDir.appendingPathComponent("session.json", isDirectory: false)
        XCTAssertTrue(SessionPersistenceStore.save(makeSnapshot(version: SessionSnapshotSchema.currentVersion + 1), fileURL: snapshotURL))

        XCTAssertNil(SessionPersistenceStore.load(fileURL: snapshotURL))
    }

    func testLoadRejectsSnapshotContainingOnlyEmptyWindows() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-empty-windows-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshotURL = root.appendingPathComponent("session.json")
        var snapshot = makeSnapshot(version: SessionSnapshotSchema.currentVersion)
        snapshot.windows[0].workspaceManager.workspaces = []
        snapshot.windows.append(snapshot.windows[0])
        XCTAssertTrue(SessionPersistenceStore.save(snapshot, fileURL: snapshotURL))
        let savedData = try Data(contentsOf: snapshotURL)

        XCTAssertNil(SessionPersistenceStore.load(fileURL: snapshotURL))
        XCTAssertEqual(try Data(contentsOf: snapshotURL), savedData, "Loading must not rewrite session history")
    }

    func testLoadDropsEmptyWindowsAndPreservesValidWindowsInOrder() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-mixed-windows-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshotURL = root.appendingPathComponent("session.json")
        var snapshot = makeSnapshot(version: SessionSnapshotSchema.currentVersion)
        let first = snapshot.windows[0]
        let second = makeSnapshot(version: SessionSnapshotSchema.currentVersion).windows[0]
        var empty = first
        empty.workspaceManager.workspaces = []
        snapshot.windows = [empty, first, empty, second, empty]
        XCTAssertTrue(SessionPersistenceStore.save(snapshot, fileURL: snapshotURL))
        let savedData = try Data(contentsOf: snapshotURL)

        let loaded = try XCTUnwrap(SessionPersistenceStore.load(fileURL: snapshotURL))
        var expected = snapshot
        expected.windows = [first, second]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(loaded), try encoder.encode(expected))
        XCTAssertEqual(try Data(contentsOf: snapshotURL), savedData, "Loading must not rewrite session history")
    }

    func testDefaultSnapshotPathSanitizesBundleIdentifier() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-session-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let path = SessionPersistenceStore.defaultSnapshotFileURL(
            bundleIdentifier: "com.example/unsafe id",
            appSupportDirectory: tempDir
        )

        XCTAssertNotNil(path)
        XCTAssertTrue(path?.path.contains("com.example_unsafe_id") == true)
    }

    func testRestorePolicySkipsWhenLaunchHasExplicitArguments() {
        let shouldRestore = SessionRestorePolicy.shouldAttemptRestore(
            arguments: ["/Applications/cmux.app/Contents/MacOS/cmux", "--window", "window:1"],
            environment: [:]
        )

        XCTAssertFalse(shouldRestore)
    }

    func testRestorePolicyAllowsFinderStyleLaunchArgumentsOnly() {
        let shouldRestore = SessionRestorePolicy.shouldAttemptRestore(
            arguments: ["/Applications/cmux.app/Contents/MacOS/cmux", "-psn_0_12345"],
            environment: [:]
        )

        XCTAssertTrue(shouldRestore)
    }

    func testRestorePolicySkipsWhenRunningUnderXCTest() {
        let shouldRestore = SessionRestorePolicy.shouldAttemptRestore(
            arguments: ["/Applications/cmux.app/Contents/MacOS/cmux"],
            environment: ["XCTestConfigurationFilePath": "/tmp/xctest.xctestconfiguration"]
        )

        XCTAssertFalse(shouldRestore)
    }

    // MARK: - QA launch policy

    func testQALaunchPolicyOffWhenUnset() {
        XCTAssertEqual(QALaunchPolicy.current(environment: [:]), .off)
        XCTAssertEqual(QALaunchPolicy.current(environment: ["C11_QA_LAUNCH": "  "]), .off)
        XCTAssertFalse(QALaunchPolicy.current(environment: [:]).isActive)
    }

    func testQALaunchPolicyFreshForNonResumeValues() {
        for value in ["fresh", "FRESH", "none", "0", "1", "yes", "clean"] {
            let policy = QALaunchPolicy.current(environment: ["C11_QA_LAUNCH": value])
            XCTAssertEqual(policy, .on(.fresh), "value=\(value)")
            XCTAssertTrue(policy.isActive)
            XCTAssertTrue(policy.shouldStartFresh)
            XCTAssertFalse(policy.shouldResume)
        }
    }

    func testQALaunchPolicyResumeValues() {
        for value in ["resume", "RESUME", " restore ", "Resume"] {
            let policy = QALaunchPolicy.current(environment: ["C11_QA_LAUNCH": value])
            XCTAssertEqual(policy, .on(.resume), "value=\(value)")
            XCTAssertTrue(policy.isActive)
            XCTAssertTrue(policy.shouldResume)
            XCTAssertFalse(policy.shouldStartFresh)
        }
    }

    func testQALaunchSuppressesNotificationSettingsPrompt() {
        func decision(_ environment: [String: String], prompted: Bool = false) -> Bool {
            TerminalNotificationStore.shouldPresentNotificationSettingsPrompt(
                qa: QALaunchPolicy.current(environment: environment),
                hasPromptedForSettings: prompted
            )
        }

        XCTAssertFalse(decision(["C11_QA_LAUNCH": "fresh"]))
        XCTAssertFalse(decision(["C11_QA_LAUNCH": "resume"]))
        XCTAssertFalse(decision(["C11_QA_LAUNCH": "FRESH"]))
        XCTAssertFalse(decision(["CMUX_QA_LAUNCH": "resume"]))
        XCTAssertTrue(decision([:]))
        XCTAssertTrue(decision(["C11_QA_LAUNCH": ""]))
        XCTAssertTrue(decision(["C11_QA_LAUNCH": "  "]))
        // A normal launch still presents at most once.
        XCTAssertFalse(decision([:], prompted: true))
        XCTAssertFalse(decision(["C11_QA_LAUNCH": "fresh"], prompted: true))
    }

    @MainActor
    func testQALaunchSuppressesNotificationPromptAtStoreBoundary() {
        let store = TerminalNotificationStore.makeForNotificationCommandTesting()
        var windowLookups = 0
        store.configureNotificationSettingsPromptHooksForTesting(
            windowProvider: {
                windowLookups += 1
                return nil
            },
            alertFactory: { NSAlert() },
            scheduler: { _, _ in },
            urlOpener: { _ in },
            qaPolicyProvider: { .on(.fresh) }
        )

        store.promptToEnableNotificationsForTesting()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertEqual(windowLookups, 0, "the QA guard must suppress the production prompt call")
    }

    func testFirstRunWelcomeDoesNotPersistInQALaunches() {
        XCTAssertFalse(WelcomeSettings.shouldAutoPresentFirstRunWelcome(qa: .on(.fresh), hasShown: false))
        XCTAssertFalse(WelcomeSettings.shouldAutoPresentFirstRunWelcome(qa: .on(.resume), hasShown: false))
        XCTAssertFalse(WelcomeSettings.shouldAutoPresentFirstRunWelcome(qa: .off, hasShown: true))
        XCTAssertTrue(WelcomeSettings.shouldAutoPresentFirstRunWelcome(qa: .off, hasShown: false))
    }

    @MainActor
    func testWorkspaceCreationDoesNotRequestFirstRunWelcomeDuringQALaunch() throws {
        // C11H-302: a suite of its own. The parallel test workers share one
        // standard domain, and other tests write these keys concurrently.
        let suiteName = "c11.sessionPersistence.qaWelcome.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        // The manager's own first workspace neither welcomes nor builds a grid.
        defaults.set(true, forKey: WelcomeSettings.shownKey)
        defaults.set(false, forKey: DefaultGridSettings.enabledKey)

        let manager = WorkspaceManager(welcomeDefaults: defaults)
        // The test-host suppression (C11H-317) would hide the QA guard.
        manager.suppressesFirstRunLayout = false
        manager.qaLaunchPolicyProvider = { .on(.fresh) }
        var welcomeRequests = 0
        manager.firstRunWelcomeRequestForTesting = { _ in welcomeRequests += 1 }
        defaults.set(false, forKey: WelcomeSettings.shownKey)

        _ = manager.addWorkspace(select: true)

        XCTAssertEqual(welcomeRequests, 0, "QA workspace creation must not start the first-run welcome flow")
    }

    /// C11H-317: in an XCTest process, `WorkspaceManager.init`'s own first
    /// workspace requests neither the Welcome quad nor the default grid.
    /// Fails with the suppression removed: the first manager asks for the
    /// welcome (QA off), the second for the grid (whatever the QA policy).
    @MainActor
    func testWorkspaceManagerInXCTestProcessRequestsNoFirstRunLayout() throws {
        XCTAssertTrue(QALaunchPolicy.isHostedTestProcess(environment: ["XCTestConfigurationFilePath": "/x"]))
        XCTAssertFalse(QALaunchPolicy.isHostedTestProcess(environment: [:]))
        XCTAssertFalse(QALaunchPolicy.isHostedTestProcess(environment: ["C11_QA_LAUNCH": "fresh"]))
        for welcomeShown in [false, true] {
            let suiteName = "c11.sessionPersistence.testHostLayout.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            defaults.set(welcomeShown, forKey: WelcomeSettings.shownKey)
            defaults.set(true, forKey: DefaultGridSettings.enabledKey)

            let manager = WorkspaceManager(welcomeDefaults: defaults)

            XCTAssertTrue(manager.suppressesFirstRunLayout)
            XCTAssertEqual(manager.welcomeQuadRequestCount, 0, "welcomeShown=\(welcomeShown)")
            XCTAssertEqual(manager.defaultGridRequestCount, 0, "welcomeShown=\(welcomeShown)")
        }
    }

    func testQALaunchPolicyDualReadsLegacyKeyButC11Wins() {
        XCTAssertEqual(
            QALaunchPolicy.current(environment: ["CMUX_QA_LAUNCH": "resume"]),
            .on(.resume)
        )
        // C11_* is canonical and wins when both are present.
        XCTAssertEqual(
            QALaunchPolicy.current(environment: [
                "C11_QA_LAUNCH": "fresh",
                "CMUX_QA_LAUNCH": "resume",
            ]),
            .on(.fresh)
        )
    }

    func testRestorePolicyFreshQALaunchSkipsRestore() {
        // QA fresh: no snapshot load even though there are no explicit args.
        let shouldRestore = SessionRestorePolicy.shouldAttemptRestore(
            arguments: ["/Applications/cmux.app/Contents/MacOS/cmux"],
            environment: ["C11_QA_LAUNCH": "fresh"]
        )
        XCTAssertFalse(shouldRestore)
    }

    func testRestorePolicyResumeQALaunchForcesRestore() {
        // QA resume wins even over markers that would normally skip restore
        // (test detection, disable flag), so the resume decision is the flag's.
        let shouldRestore = SessionRestorePolicy.shouldAttemptRestore(
            arguments: ["/Applications/cmux.app/Contents/MacOS/cmux"],
            environment: [
                "C11_QA_LAUNCH": "resume",
                "CMUX_DISABLE_SESSION_RESTORE": "1",
                "XCTestConfigurationFilePath": "/tmp/xctest.xctestconfiguration",
            ]
        )
        XCTAssertTrue(shouldRestore)
    }

    func testSidebarWidthSanitizationClampsToPolicyRange() {
        XCTAssertEqual(
            SessionPersistencePolicy.sanitizedSidebarWidth(-20),
            SessionPersistencePolicy.minimumSidebarWidth,
            accuracy: 0.001
        )
        XCTAssertEqual(
            SessionPersistencePolicy.sanitizedSidebarWidth(10_000),
            SessionPersistencePolicy.maximumSidebarWidth,
            accuracy: 0.001
        )
        XCTAssertEqual(
            SessionPersistencePolicy.sanitizedSidebarWidth(nil),
            SessionPersistencePolicy.defaultSidebarWidth,
            accuracy: 0.001
        )
    }

    func testSessionRectSnapshotEncodesXYWidthHeightKeys() throws {
        let snapshot = SessionRectSnapshot(x: 101.25, y: 202.5, width: 903.75, height: 704.5)
        let data = try JSONEncoder().encode(snapshot)
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Double])

        XCTAssertEqual(Set(object.keys), Set(["x", "y", "width", "height"]))
        XCTAssertEqual(try XCTUnwrap(object["x"]), 101.25, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(object["y"]), 202.5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(object["width"]), 903.75, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(object["height"]), 704.5, accuracy: 0.001)
    }

    func testSessionBrowserPanelSnapshotHistoryRoundTrip() throws {
        let profileID = try XCTUnwrap(UUID(uuidString: "8F03A658-5A84-428B-AD03-5A6D04692F64"))
        let source = SessionBrowserPanelSnapshot(
            urlString: "https://example.com/current",
            profileID: profileID,
            shouldRenderWebView: true,
            pageZoom: 1.2,
            developerToolsVisible: true,
            backHistoryURLStrings: [
                "https://example.com/a",
                "https://example.com/b"
            ],
            forwardHistoryURLStrings: [
                "https://example.com/d"
            ]
        )

        let data = try JSONEncoder().encode(source)
        let decoded = try JSONDecoder().decode(SessionBrowserPanelSnapshot.self, from: data)
        XCTAssertEqual(decoded.urlString, source.urlString)
        XCTAssertEqual(decoded.profileID, source.profileID)
        XCTAssertEqual(decoded.backHistoryURLStrings, source.backHistoryURLStrings)
        XCTAssertEqual(decoded.forwardHistoryURLStrings, source.forwardHistoryURLStrings)
    }

    func testSessionBrowserCompanionLinkRoundTripsWithoutChangingSchemaVersion() throws {
        let linkedID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        var source = SessionBrowserPanelSnapshot(
            urlString: "https://example.com/current",
            profileID: nil,
            shouldRenderWebView: true,
            pageZoom: 1,
            developerToolsVisible: false,
            backHistoryURLStrings: nil,
            forwardHistoryURLStrings: nil
        )
        source.linkedAgent = AgentPanelLink(
            surfaceID: linkedID,
            lastKnownName: "Build agent"
        )

        let decoded = try JSONDecoder().decode(
            SessionBrowserPanelSnapshot.self,
            from: JSONEncoder().encode(source)
        )
        XCTAssertEqual(decoded.linkedAgent, source.linkedAgent)
        XCTAssertEqual(SessionSnapshotSchema.currentVersion, 1)
    }

    func testSessionBrowserPanelSnapshotHistoryDecodesWhenKeysAreMissing() throws {
        let json = """
        {
          "urlString": "https://example.com/current",
          "shouldRenderWebView": true,
          "pageZoom": 1.0,
          "developerToolsVisible": false
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(SessionBrowserPanelSnapshot.self, from: json)
        XCTAssertEqual(decoded.urlString, "https://example.com/current")
        XCTAssertNil(decoded.profileID)
        XCTAssertNil(decoded.backHistoryURLStrings)
        XCTAssertNil(decoded.forwardHistoryURLStrings)
        XCTAssertNil(decoded.linkedAgent)
    }

    func testPrefeatureSessionV1FixtureDecodesWithNoCompanionState() throws {
        let fixture = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/agent-companion/prefeature-session-v1.json")
        let decoded = try JSONDecoder().decode(
            AppSessionSnapshot.self,
            from: Data(contentsOf: fixture)
        )
        let workspace = try XCTUnwrap(decoded.windows.first?.workspaceManager.workspaces.first)
        let browser = try XCTUnwrap(workspace.panels.first?.browser)
        XCTAssertEqual(decoded.version, 1)
        XCTAssertNil(workspace.activeAgentSurfaceId)
        XCTAssertNil(browser.linkedAgent)
    }

    /// Session decode is all-or-nothing (`decodeSnapshot`), so the on-disk
    /// keys of the companion fields are pinned by decoding a literal file in
    /// the current format, not by round-tripping a constructed snapshot.
    private static let currentFormatCompanionSessionJSON = """
    {
      "version": \(SessionSnapshotSchema.currentVersion),
      "createdAt": 0,
      "windows": [
        {
          "tabManager": {
            "selectedWorkspaceIndex": 0,
            "workspaces": [
              {
                "id": "11111111-1111-1111-1111-111111111111",
                "processTitle": "Fixture",
                "customTitle": "Fixture workspace",
                "isPinned": false,
                "currentDirectory": "/tmp",
                "focusedPanelId": "22222222-2222-2222-2222-222222222222",
                "layout": {
                  "type": "pane",
                  "pane": {
                    "panelIds": [
                      "22222222-2222-2222-2222-222222222222",
                      "33333333-3333-3333-3333-333333333333"
                    ],
                    "selectedPanelId": "33333333-3333-3333-3333-333333333333"
                  }
                },
                "panels": [
                  {
                    "id": "22222222-2222-2222-2222-222222222222",
                    "type": "terminal",
                    "isPinned": false,
                    "isManuallyUnread": false,
                    "listeningPorts": [],
                    "terminal": {"workingDirectory": "/tmp"}
                  },
                  {
                    "id": "33333333-3333-3333-3333-333333333333",
                    "type": "browser",
                    "isPinned": false,
                    "isManuallyUnread": false,
                    "listeningPorts": [],
                    "browser": {
                      "urlString": "https://example.invalid/",
                      "shouldRenderWebView": true,
                      "pageZoom": 1,
                      "developerToolsVisible": false,
                      "linkedAgent": {
                        "surfaceID": "22222222-2222-2222-2222-222222222222",
                        "lastKnownName": "Fixture agent"
                      }
                    }
                  }
                ],
                "statusEntries": [],
                "logEntries": [],
                "activeAgentSurfaceId": "22222222-2222-2222-2222-222222222222"
              }
            ]
          },
          "sidebar": {"isVisible": true, "selection": "tabs"}
        }
      ]
    }
    """

    func testCurrentFormatSessionFileDecodesCompanionFieldsAndReencodesSameKeys() throws {
        let agentID = try XCTUnwrap(UUID(uuidString: "22222222-2222-2222-2222-222222222222"))
        let data = Data(Self.currentFormatCompanionSessionJSON.utf8)

        let decoded = try JSONDecoder().decode(AppSessionSnapshot.self, from: data)
        XCTAssertEqual(decoded.version, SessionSnapshotSchema.currentVersion)
        let workspace = try XCTUnwrap(decoded.windows.first?.workspaceManager.workspaces.first)
        XCTAssertEqual(workspace.activeAgentSurfaceId, agentID)
        XCTAssertEqual(workspace.customTitle, "Fixture workspace")
        XCTAssertEqual(workspace.panels.count, 2)
        let link = try XCTUnwrap(workspace.panels[1].browser?.linkedAgent)
        XCTAssertEqual(link, AgentPanelLink(surfaceID: agentID, lastKnownName: "Fixture agent"))

        // The real loader path (all-or-nothing decode + version gate).
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-session-pin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("session.json", isDirectory: false)
        try data.write(to: fileURL)
        let loaded = try XCTUnwrap(SessionPersistenceStore.load(fileURL: fileURL))
        let loadedWorkspace = try XCTUnwrap(loaded.windows.first?.workspaceManager.workspaces.first)
        XCTAssertEqual(loadedWorkspace.activeAgentSurfaceId, agentID)
        XCTAssertEqual(loadedWorkspace.panels[1].browser?.linkedAgent?.surfaceID, agentID)

        // Re-encoding writes the same on-disk keys.
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any]
        )
        let window = try XCTUnwrap((object["windows"] as? [[String: Any]])?.first)
        let manager = try XCTUnwrap(window["tabManager"] as? [String: Any])
        let workspaceObject = try XCTUnwrap((manager["workspaces"] as? [[String: Any]])?.first)
        XCTAssertEqual(workspaceObject["activeAgentSurfaceId"] as? String, agentID.uuidString)
        XCTAssertNotNil(workspaceObject["panels"])
        XCTAssertNotNil(workspaceObject["focusedPanelId"])
        let panels = try XCTUnwrap(workspaceObject["panels"] as? [[String: Any]])
        let browser = try XCTUnwrap(panels[1]["browser"] as? [String: Any])
        let linkObject = try XCTUnwrap(browser["linkedAgent"] as? [String: Any])
        XCTAssertEqual(Set(linkObject.keys), ["surfaceID", "lastKnownName"])
        XCTAssertEqual(linkObject["surfaceID"] as? String, agentID.uuidString)
        XCTAssertEqual(linkObject["lastKnownName"] as? String, "Fixture agent")
    }

    func testSessionActiveAgentContextRoundTripsButIsOptional() throws {
        let activeID = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-1111-2222-3333-BBBBBBBBBBBB"))
        var snapshot = makeSnapshot(version: 1)
        snapshot.windows[0].workspaceManager.workspaces[0].activeAgentSurfaceId = activeID

        let decoded = try JSONDecoder().decode(
            AppSessionSnapshot.self,
            from: JSONEncoder().encode(snapshot)
        )
        XCTAssertEqual(
            decoded.windows[0].workspaceManager.workspaces[0].activeAgentSurfaceId,
            activeID
        )
    }

    func testScrollbackReplayEnvironmentWritesReplayFile() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-scrollback-replay-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let environment = SessionScrollbackReplayStore.replayEnvironment(
            for: "line one\nline two\n",
            tempDirectory: tempDir
        )

        let path = environment[SessionScrollbackReplayStore.environmentKey]
        XCTAssertNotNil(path)
        XCTAssertTrue(path?.hasPrefix(tempDir.path) == true)

        guard let path else { return }
        let contents = try? String(contentsOfFile: path, encoding: .utf8)
        XCTAssertEqual(contents, "line one\nline two\n")
    }

    func testScrollbackReplayEnvironmentSkipsWhitespaceOnlyContent() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-scrollback-replay-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let environment = SessionScrollbackReplayStore.replayEnvironment(
            for: " \n\t  ",
            tempDirectory: tempDir
        )

        XCTAssertTrue(environment.isEmpty)
    }

    func testScrollbackReplayEnvironmentPreservesANSIColorSequences() {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-scrollback-replay-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let red = "\u{001B}[31m"
        let reset = "\u{001B}[0m"
        let source = "\(red)RED\(reset)\n"
        let environment = SessionScrollbackReplayStore.replayEnvironment(
            for: source,
            tempDirectory: tempDir
        )

        guard let path = environment[SessionScrollbackReplayStore.environmentKey] else {
            XCTFail("Expected replay file path")
            return
        }

        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else {
            XCTFail("Expected replay file contents")
            return
        }

        XCTAssertTrue(contents.contains("\(red)RED\(reset)"))
        XCTAssertTrue(contents.hasPrefix(reset))
        XCTAssertTrue(contents.hasSuffix(reset))
    }

    func testTruncatedScrollbackAvoidsLeadingPartialANSICSISequence() {
        let maxChars = SessionPersistencePolicy.maxScrollbackCharactersPerTerminal
        let source = "\u{001B}[31m"
            + String(repeating: "X", count: maxChars - 7)
            + "\u{001B}[0m"

        guard let truncated = SessionPersistencePolicy.truncatedScrollback(source) else {
            XCTFail("Expected truncated scrollback")
            return
        }

        XCTAssertFalse(truncated.hasPrefix("31m"))
        XCTAssertFalse(truncated.hasPrefix("[31m"))
        XCTAssertFalse(truncated.hasPrefix("m"))
    }

    func testNormalizedExportedScreenPathAcceptsAbsoluteAndFileURL() {
        XCTAssertEqual(
            TerminalController.normalizedExportedScreenPath("/tmp/cmux-screen.txt"),
            "/tmp/cmux-screen.txt"
        )
        XCTAssertEqual(
            TerminalController.normalizedExportedScreenPath(" file:///tmp/cmux-screen.txt "),
            "/tmp/cmux-screen.txt"
        )
    }

    func testNormalizedExportedScreenPathRejectsRelativeAndWhitespace() {
        XCTAssertNil(TerminalController.normalizedExportedScreenPath("relative/path.txt"))
        XCTAssertNil(TerminalController.normalizedExportedScreenPath("   "))
        XCTAssertNil(TerminalController.normalizedExportedScreenPath(nil))
    }

    func testShouldRemoveExportedScreenDirectoryOnlyWithinTemporaryRoot() {
        let tempRoot = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("cmux-export-tests-\(UUID().uuidString)", isDirectory: true)
        let tempFile = tempRoot
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("screen.txt", isDirectory: false)
        let outsideFile = URL(fileURLWithPath: "/Users/example/screen.txt")

        XCTAssertTrue(
            TerminalController.shouldRemoveExportedScreenDirectory(
                fileURL: tempFile,
                temporaryDirectory: tempRoot
            )
        )
        XCTAssertFalse(
            TerminalController.shouldRemoveExportedScreenDirectory(
                fileURL: outsideFile,
                temporaryDirectory: tempRoot
            )
        )
    }

    func testShouldRemoveExportedScreenFileOnlyWithinTemporaryRoot() {
        let tempRoot = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("cmux-export-tests-\(UUID().uuidString)", isDirectory: true)
        let tempFile = tempRoot
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("screen.txt", isDirectory: false)
        let outsideFile = URL(fileURLWithPath: "/Users/example/screen.txt")

        XCTAssertTrue(
            TerminalController.shouldRemoveExportedScreenFile(
                fileURL: tempFile,
                temporaryDirectory: tempRoot
            )
        )
        XCTAssertFalse(
            TerminalController.shouldRemoveExportedScreenFile(
                fileURL: outsideFile,
                temporaryDirectory: tempRoot
            )
        )
    }

    func testWindowUnregisterSnapshotPersistencePolicy() {
        XCTAssertTrue(
            AppDelegate.shouldPersistSnapshotOnWindowUnregister(isTerminatingApp: false)
        )
        XCTAssertFalse(
            AppDelegate.shouldPersistSnapshotOnWindowUnregister(isTerminatingApp: true)
        )
        XCTAssertFalse(
            AppDelegate.shouldRemoveSnapshotWhenNoWindowsRemainOnWindowUnregister(isTerminatingApp: false)
        )
        XCTAssertFalse(
            AppDelegate.shouldRemoveSnapshotWhenNoWindowsRemainOnWindowUnregister(isTerminatingApp: true)
        )
    }

    func testFirstOverwriteArchivesThePreviousSessionOnce() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-session-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshotURL = tempDir.appendingPathComponent("session.json", isDirectory: false)
        let previous = Data("previous session".utf8)
        try previous.write(to: snapshotURL)

        var snapshot = makeSnapshot(version: SessionSnapshotSchema.currentVersion)
        XCTAssertTrue(SessionPersistenceStore.save(snapshot, fileURL: snapshotURL))
        snapshot.createdAt += 1
        XCTAssertTrue(SessionPersistenceStore.save(snapshot, fileURL: snapshotURL))

        let archives = SessionPersistenceStore.historyFileURLs(for: snapshotURL)
        XCTAssertEqual(archives.count, 1)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(archives.first)), previous)
        XCTAssertNotNil(SessionPersistenceStore.load(fileURL: snapshotURL))
    }

    func testRemoveSnapshotArchivesThePreviousSessionFirst() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-session-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshotURL = tempDir.appendingPathComponent("session.json", isDirectory: false)
        let previous = Data("previous session".utf8)
        try previous.write(to: snapshotURL)

        SessionPersistenceStore.removeSnapshot(fileURL: snapshotURL)

        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotURL.path))
        let archives = SessionPersistenceStore.historyFileURLs(for: snapshotURL)
        XCTAssertEqual(archives.count, 1)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(archives.first)), previous)
    }

    func testSessionHistoryKeepsTheNewestCopies() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-session-history-\(UUID().uuidString)", isDirectory: true)
        let snapshotURL = tempDir.appendingPathComponent("session.json", isDirectory: false)
        let historyDir = SessionPersistenceStore.historyDirectoryURL(for: snapshotURL)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let retention = SessionPersistenceStore.historyRetentionCount
        for day in 1...(retention + 2) {
            let name = String(format: "session-200001%02dT000000.000Z.json", day)
            try Data("old".utf8).write(to: historyDir.appendingPathComponent(name))
        }
        try Data("previous session".utf8).write(to: snapshotURL)

        SessionPersistenceStore.archiveBeforeFirstOverwrite(fileURL: snapshotURL)

        let archives = SessionPersistenceStore.historyFileURLs(for: snapshotURL)
        XCTAssertEqual(archives.count, retention)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(archives.first)), Data("previous session".utf8))
        XCTAssertFalse(archives.contains { $0.lastPathComponent == "session-20000101T000000.000Z.json" })
    }

    func testSessionHistoryKeepsPrefixSharingStemsApart() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-session-history-\(UUID().uuidString)", isDirectory: true)
        let fooURL = tempDir.appendingPathComponent("session-dev.foo.json", isDirectory: false)
        let historyDir = SessionPersistenceStore.historyDirectoryURL(for: fooURL)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        try Data("foo".utf8).write(to: historyDir.appendingPathComponent("session-dev.foo-20260101T000000.000Z.json"))
        try Data("bar".utf8).write(to: historyDir.appendingPathComponent("session-dev.foo-bar-20260102T000000.000Z.json"))

        let archives = SessionPersistenceStore.historyFileURLs(for: fooURL)
        XCTAssertEqual(archives.map(\.lastPathComponent), ["session-dev.foo-20260101T000000.000Z.json"])
    }

    func testShouldSkipSessionSaveDuringStartupRestorePolicy() {
        XCTAssertTrue(
            AppDelegate.shouldSkipSessionSaveDuringStartupRestore(
                isApplyingStartupSessionRestore: true,
                includeScrollback: false
            )
        )
        XCTAssertFalse(
            AppDelegate.shouldSkipSessionSaveDuringStartupRestore(
                isApplyingStartupSessionRestore: true,
                includeScrollback: true
            )
        )
        XCTAssertFalse(
            AppDelegate.shouldSkipSessionSaveDuringStartupRestore(
                isApplyingStartupSessionRestore: false,
                includeScrollback: false
            )
        )
    }

    /// C11H-100: only the first TERM starts the clean quit; one that lands while it runs does
    /// nothing. The source itself is never installed here: the test process keeps TERM's default.
    func testOnlyTheFirstTerminationSignalStartsTheCleanQuit() {
        let quit = TerminationSignalQuit()
        var quits = 0
        XCTAssertTrue(quit.received { quits += 1 })
        XCTAssertFalse(quit.received { quits += 1 })
        XCTAssertFalse(quit.received { quits += 1 })
        XCTAssertEqual(quits, 1)
    }

    func testResigningActiveDoesNotSaveSessionSnapshot() async {
        await MainActor.run {
            let hostDelegateBeforeFixture = AppDelegate.shared
            let hostControllerManagerBeforeFixture = TerminalController.shared.workspaceManager
            defer {
                AppDelegate.shared = hostDelegateBeforeFixture
                TerminalController.shared.workspaceManager = hostControllerManagerBeforeFixture
            }
            let app = AppDelegate()
            var saveCount = 0
            app.resignSnapshotWriterOverrideForTesting = {
                saveCount += 1
            }

            app.applicationWillResignActive(
                Notification(name: NSApplication.willResignActiveNotification)
            )

            XCTAssertEqual(
                saveCount,
                0,
                "applicationWillResignActive must not synchronously invoke the snapshot writer"
            )
        }
    }

    func testSessionAutosaveTickPolicySkipsWhenTerminating() {
        XCTAssertTrue(
            AppDelegate.shouldRunSessionAutosaveTick(isTerminatingApp: false)
        )
        XCTAssertFalse(
            AppDelegate.shouldRunSessionAutosaveTick(isTerminatingApp: true)
        )
    }

    func testSessionSnapshotSynchronousWritePolicy() {
        XCTAssertFalse(
            AppDelegate.shouldWriteSessionSnapshotSynchronously(
                isTerminatingApp: false,
                includeScrollback: false
            )
        )
        XCTAssertFalse(
            AppDelegate.shouldWriteSessionSnapshotSynchronously(
                isTerminatingApp: false,
                includeScrollback: true
            )
        )
        XCTAssertFalse(
            AppDelegate.shouldWriteSessionSnapshotSynchronously(
                isTerminatingApp: true,
                includeScrollback: false
            )
        )
        XCTAssertTrue(
            AppDelegate.shouldWriteSessionSnapshotSynchronously(
                isTerminatingApp: true,
                includeScrollback: true
            )
        )
    }

    func testUnchangedAutosaveFingerprintSkipsWithinStalenessWindow() {
        let now = Date()
        XCTAssertTrue(
            AppDelegate.shouldSkipSessionAutosaveForUnchangedFingerprint(
                isTerminatingApp: false,
                includeScrollback: false,
                previousFingerprint: 1234,
                currentFingerprint: 1234,
                lastPersistedAt: now.addingTimeInterval(-5),
                now: now,
                maximumAutosaveSkippableInterval: 60
            )
        )
    }

    func testUnchangedAutosaveFingerprintDoesNotSkipAfterStalenessWindow() {
        let now = Date()
        XCTAssertFalse(
            AppDelegate.shouldSkipSessionAutosaveForUnchangedFingerprint(
                isTerminatingApp: false,
                includeScrollback: false,
                previousFingerprint: 1234,
                currentFingerprint: 1234,
                lastPersistedAt: now.addingTimeInterval(-120),
                now: now,
                maximumAutosaveSkippableInterval: 60
            )
        )
    }

    func testUnchangedAutosaveFingerprintNeverSkipsTerminatingOrScrollbackWrites() {
        let now = Date()
        XCTAssertFalse(
            AppDelegate.shouldSkipSessionAutosaveForUnchangedFingerprint(
                isTerminatingApp: true,
                includeScrollback: false,
                previousFingerprint: 1234,
                currentFingerprint: 1234,
                lastPersistedAt: now.addingTimeInterval(-1),
                now: now
            )
        )
        XCTAssertFalse(
            AppDelegate.shouldSkipSessionAutosaveForUnchangedFingerprint(
                isTerminatingApp: false,
                includeScrollback: true,
                previousFingerprint: 1234,
                currentFingerprint: 1234,
                lastPersistedAt: now.addingTimeInterval(-1),
                now: now
            )
        )
    }

    func testResolvedWindowFramePrefersSavedDisplayIdentity() {
        let savedFrame = SessionRectSnapshot(x: 1_050, y: 100, width: 900, height: 640)
        let savedDisplay = SessionDisplaySnapshot(
            displayID: 2,
            frame: SessionRectSnapshot(x: 1_000, y: 0, width: 1_000, height: 800),
            visibleFrame: SessionRectSnapshot(x: 1_000, y: 0, width: 1_000, height: 800)
        )

        // Display 1 and 2 swapped horizontal positions between snapshot and restore.
        let display1 = AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            frame: CGRect(x: 1_000, y: 0, width: 1_000, height: 800),
            visibleFrame: CGRect(x: 1_000, y: 0, width: 1_000, height: 800)
        )
        let display2 = AppDelegate.SessionDisplayGeometry(
            displayID: 2,
            frame: CGRect(x: 0, y: 0, width: 1_000, height: 800),
            visibleFrame: CGRect(x: 0, y: 0, width: 1_000, height: 800)
        )

        let restored = AppDelegate.resolvedWindowFrame(
            from: savedFrame,
            display: savedDisplay,
            availableDisplays: [display1, display2],
            fallbackDisplay: display1
        )

        XCTAssertNotNil(restored)
        guard let restored else { return }
        XCTAssertTrue(display2.visibleFrame.intersects(restored))
        XCTAssertFalse(display1.visibleFrame.intersects(restored))
        XCTAssertEqual(restored.width, 900, accuracy: 0.001)
        XCTAssertEqual(restored.height, 640, accuracy: 0.001)
        XCTAssertEqual(restored.minX, 50, accuracy: 0.001)
        XCTAssertEqual(restored.minY, 100, accuracy: 0.001)
    }

    func testResolvedWindowFrameKeepsIntersectingFrameWithoutDisplayMetadata() {
        let savedFrame = SessionRectSnapshot(x: 120, y: 80, width: 950, height: 650)
        let display = AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1_200, height: 900),
            visibleFrame: CGRect(x: 0, y: 0, width: 1_200, height: 900)
        )

        let restored = AppDelegate.resolvedWindowFrame(
            from: savedFrame,
            display: nil,
            availableDisplays: [display],
            fallbackDisplay: display
        )

        XCTAssertNotNil(restored)
        guard let restored else { return }
        XCTAssertEqual(restored.minX, 120, accuracy: 0.001)
        XCTAssertEqual(restored.minY, 80, accuracy: 0.001)
        XCTAssertEqual(restored.width, 950, accuracy: 0.001)
        XCTAssertEqual(restored.height, 650, accuracy: 0.001)
    }

    func testResolvedWindowFrameExpandsSavedFrameBelowMinimumSize() {
        let savedFrame = SessionRectSnapshot(x: 120, y: 80, width: 420, height: 900)
        let display = AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1_440, height: 1_000),
            visibleFrame: CGRect(x: 0, y: 0, width: 1_440, height: 1_000)
        )

        let restored = AppDelegate.resolvedWindowFrame(
            from: savedFrame,
            display: SessionDisplaySnapshot(
                displayID: 1,
                frame: SessionRectSnapshot(x: 0, y: 0, width: 1_440, height: 1_000),
                visibleFrame: SessionRectSnapshot(x: 0, y: 0, width: 1_440, height: 1_000)
            ),
            availableDisplays: [display],
            fallbackDisplay: display
        )

        XCTAssertNotNil(restored)
        guard let restored else { return }
        XCTAssertEqual(restored.minX, 120, accuracy: 0.001)
        XCTAssertEqual(restored.minY, 80, accuracy: 0.001)
        XCTAssertEqual(restored.width, CGFloat(SessionPersistencePolicy.minimumWindowWidth), accuracy: 0.001)
        XCTAssertEqual(restored.height, 900, accuracy: 0.001)
    }

    func testFirstLaunchPrimaryWindowFrameUsesCenteredDefaultSize() {
        let display = AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1_600, height: 1_000),
            visibleFrame: CGRect(x: 0, y: 0, width: 1_600, height: 1_000)
        )

        let frame = AppDelegate.firstLaunchPrimaryWindowFrame(
            window: nil,
            fallbackDisplay: display
        )

        XCTAssertNotNil(frame)
        guard let frame else { return }
        XCTAssertEqual(frame.width, CGFloat(SessionPersistencePolicy.defaultWindowWidth), accuracy: 0.001)
        XCTAssertEqual(frame.height, CGFloat(SessionPersistencePolicy.defaultWindowHeight), accuracy: 0.001)
        XCTAssertEqual(frame.midX, display.visibleFrame.midX, accuracy: 0.001)
        XCTAssertEqual(frame.midY, display.visibleFrame.midY, accuracy: 0.001)
    }

    func testResolvedStartupPrimaryWindowFrameFallsBackToPersistedGeometryWhenPrimaryMissing() {
        let fallbackFrame = SessionRectSnapshot(x: 180, y: 140, width: 900, height: 640)
        let fallbackDisplay = SessionDisplaySnapshot(
            displayID: 1,
            frame: SessionRectSnapshot(x: 0, y: 0, width: 1_600, height: 1_000),
            visibleFrame: SessionRectSnapshot(x: 0, y: 0, width: 1_600, height: 1_000)
        )
        let display = AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1_600, height: 1_000),
            visibleFrame: CGRect(x: 0, y: 0, width: 1_600, height: 1_000)
        )

        let restored = AppDelegate.resolvedStartupPrimaryWindowFrame(
            primarySnapshot: nil,
            fallbackFrame: fallbackFrame,
            fallbackDisplaySnapshot: fallbackDisplay,
            availableDisplays: [display],
            fallbackDisplay: display
        )

        XCTAssertNotNil(restored)
        guard let restored else { return }
        XCTAssertEqual(restored.minX, 180, accuracy: 0.001)
        XCTAssertEqual(restored.minY, 140, accuracy: 0.001)
        XCTAssertEqual(restored.width, 900, accuracy: 0.001)
        XCTAssertEqual(restored.height, 640, accuracy: 0.001)
    }

    func testResolvedStartupPrimaryWindowFramePrefersPrimarySnapshotOverFallback() {
        let primarySnapshot = SessionWindowSnapshot(
            frame: SessionRectSnapshot(x: 220, y: 160, width: 980, height: 700),
            display: SessionDisplaySnapshot(
                displayID: 1,
                frame: SessionRectSnapshot(x: 0, y: 0, width: 1_600, height: 1_000),
                visibleFrame: SessionRectSnapshot(x: 0, y: 0, width: 1_600, height: 1_000)
            ),
            workspaceManager: SessionWorkspaceManagerSnapshot(selectedWorkspaceIndex: nil, workspaces: []),
            sidebar: SessionSidebarSnapshot(isVisible: true, selection: .tabs, width: 220)
        )
        let fallbackFrame = SessionRectSnapshot(x: 40, y: 30, width: 700, height: 500)
        let fallbackDisplay = SessionDisplaySnapshot(
            displayID: 1,
            frame: SessionRectSnapshot(x: 0, y: 0, width: 1_600, height: 1_000),
            visibleFrame: SessionRectSnapshot(x: 0, y: 0, width: 1_600, height: 1_000)
        )
        let display = AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1_600, height: 1_000),
            visibleFrame: CGRect(x: 0, y: 0, width: 1_600, height: 1_000)
        )

        let restored = AppDelegate.resolvedStartupPrimaryWindowFrame(
            primarySnapshot: primarySnapshot,
            fallbackFrame: fallbackFrame,
            fallbackDisplaySnapshot: fallbackDisplay,
            availableDisplays: [display],
            fallbackDisplay: display
        )

        XCTAssertNotNil(restored)
        guard let restored else { return }
        XCTAssertEqual(restored.minX, 220, accuracy: 0.001)
        XCTAssertEqual(restored.minY, 160, accuracy: 0.001)
        XCTAssertEqual(restored.width, 980, accuracy: 0.001)
        XCTAssertEqual(restored.height, 700, accuracy: 0.001)
    }

    func testResolvedWindowFrameCentersInFallbackDisplayWhenOffscreen() {
        let savedFrame = SessionRectSnapshot(x: 4_000, y: 4_000, width: 900, height: 700)
        let display = AppDelegate.SessionDisplayGeometry(
            displayID: 1,
            frame: CGRect(x: 0, y: 0, width: 1_000, height: 800),
            visibleFrame: CGRect(x: 0, y: 0, width: 1_000, height: 800)
        )

        let restored = AppDelegate.resolvedWindowFrame(
            from: savedFrame,
            display: nil,
            availableDisplays: [display],
            fallbackDisplay: display
        )

        XCTAssertNotNil(restored)
        guard let restored else { return }
        XCTAssertTrue(display.visibleFrame.contains(restored))
        XCTAssertEqual(restored.minX, 50, accuracy: 0.001)
        XCTAssertEqual(restored.minY, 50, accuracy: 0.001)
        XCTAssertEqual(restored.width, 900, accuracy: 0.001)
        XCTAssertEqual(restored.height, 700, accuracy: 0.001)
    }

    func testResolvedWindowFramePreservesExactGeometryWhenDisplayIsUnchanged() {
        let savedFrame = SessionRectSnapshot(x: 1_303, y: -90, width: 1_280, height: 1_410)
        let savedDisplay = SessionDisplaySnapshot(
            displayID: 2,
            frame: SessionRectSnapshot(x: 0, y: 0, width: 2_560, height: 1_440),
            visibleFrame: SessionRectSnapshot(x: 0, y: 0, width: 2_560, height: 1_410)
        )
        let display = AppDelegate.SessionDisplayGeometry(
            displayID: 2,
            frame: CGRect(x: 0, y: 0, width: 2_560, height: 1_440),
            visibleFrame: CGRect(x: 0, y: 0, width: 2_560, height: 1_410)
        )

        let restored = AppDelegate.resolvedWindowFrame(
            from: savedFrame,
            display: savedDisplay,
            availableDisplays: [display],
            fallbackDisplay: display
        )

        XCTAssertNotNil(restored)
        guard let restored else { return }
        XCTAssertEqual(restored.minX, 1_303, accuracy: 0.001)
        XCTAssertEqual(restored.minY, -90, accuracy: 0.001)
        XCTAssertEqual(restored.width, 1_280, accuracy: 0.001)
        XCTAssertEqual(restored.height, 1_410, accuracy: 0.001)
    }

    func testResolvedWindowFrameClampsWhenDisplayGeometryChangesEvenWithSameDisplayID() {
        let savedFrame = SessionRectSnapshot(x: 1_303, y: -90, width: 1_280, height: 1_410)
        let savedDisplay = SessionDisplaySnapshot(
            displayID: 2,
            frame: SessionRectSnapshot(x: 0, y: 0, width: 2_560, height: 1_440),
            visibleFrame: SessionRectSnapshot(x: 0, y: 0, width: 2_560, height: 1_410)
        )
        let resizedDisplay = AppDelegate.SessionDisplayGeometry(
            displayID: 2,
            frame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
            visibleFrame: CGRect(x: 0, y: 0, width: 1_920, height: 1_050)
        )

        let restored = AppDelegate.resolvedWindowFrame(
            from: savedFrame,
            display: savedDisplay,
            availableDisplays: [resizedDisplay],
            fallbackDisplay: resizedDisplay
        )

        XCTAssertNotNil(restored)
        guard let restored else { return }
        XCTAssertTrue(resizedDisplay.visibleFrame.contains(restored))
        XCTAssertNotEqual(restored.minX, 1_303, "Changed display geometry should clamp/remap frame")
        XCTAssertNotEqual(restored.minY, -90, "Changed display geometry should clamp/remap frame")
    }

    func testResolvedSnapshotTerminalScrollbackPrefersCaptured() {
        let resolved = Workspace.resolvedSnapshotTerminalScrollback(
            capturedScrollback: "captured-value",
            fallbackScrollback: "fallback-value"
        )

        XCTAssertEqual(resolved, "captured-value")
    }

    func testResolvedSnapshotTerminalScrollbackFallsBackWhenCaptureMissing() {
        let resolved = Workspace.resolvedSnapshotTerminalScrollback(
            capturedScrollback: nil,
            fallbackScrollback: "fallback-value"
        )

        XCTAssertEqual(resolved, "fallback-value")
    }

    func testResolvedSnapshotTerminalScrollbackTruncatesFallback() {
        let oversizedFallback = String(
            repeating: "x",
            count: SessionPersistencePolicy.maxScrollbackCharactersPerTerminal + 37
        )
        let resolved = Workspace.resolvedSnapshotTerminalScrollback(
            capturedScrollback: nil,
            fallbackScrollback: oversizedFallback
        )

        XCTAssertEqual(
            resolved?.count,
            SessionPersistencePolicy.maxScrollbackCharactersPerTerminal
        )
    }

    func testResolvedSnapshotTerminalScrollbackSkipsFallbackWhenRestoreIsUnsafe() {
        let resolved = Workspace.resolvedSnapshotTerminalScrollback(
            capturedScrollback: nil,
            fallbackScrollback: "fallback-value",
            allowFallbackScrollback: false
        )

        XCTAssertNil(resolved)
    }

    func testWorkspaceRootRoundTripsAndOlderSnapshotDefaultsToNoRoot() throws {
        var snapshot = makeSnapshot(version: SessionSnapshotSchema.currentVersion)
        snapshot.windows[0].workspaceManager.workspaces[0].rootDirectory = "/tmp/project-root"

        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(AppSessionSnapshot.self, from: encoded)
        XCTAssertEqual(
            decoded.windows[0].workspaceManager.workspaces[0].rootDirectory,
            "/tmp/project-root"
        )

        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        var windows = try XCTUnwrap(json["windows"] as? [[String: Any]])
        var window = windows[0]
        var workspaceManager = try XCTUnwrap(window["tabManager"] as? [String: Any])
        var workspaces = try XCTUnwrap(workspaceManager["workspaces"] as? [[String: Any]])
        workspaces[0].removeValue(forKey: "rootDirectory")
        workspaceManager["workspaces"] = workspaces
        window["tabManager"] = workspaceManager
        windows[0] = window
        json["windows"] = windows

        let legacyData = try JSONSerialization.data(withJSONObject: json)
        let legacyDecoded = try JSONDecoder().decode(AppSessionSnapshot.self, from: legacyData)
        XCTAssertNil(legacyDecoded.windows[0].workspaceManager.workspaces[0].rootDirectory)
    }

    func testWindowSnapshotKeepsOnDiskTabManagerKeyAcrossDecodeAndEncode() throws {
        let encoded = try JSONEncoder().encode(makeSnapshot(version: SessionSnapshotSchema.currentVersion))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let windows = try XCTUnwrap(json["windows"] as? [[String: Any]])
        let originalKeys = Set(windows[0].keys)
        XCTAssertTrue(originalKeys.contains("tabManager"))
        XCTAssertFalse(originalKeys.contains("workspaceManager"))

        // A file written by an older build carries the same keys; decoding then re-encoding keeps them.
        let decoded = try JSONDecoder().decode(AppSessionSnapshot.self, from: encoded)
        let reencoded = try JSONEncoder().encode(decoded)
        let rejson = try XCTUnwrap(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        let rewindows = try XCTUnwrap(rejson["windows"] as? [[String: Any]])
        XCTAssertEqual(Set(rewindows[0].keys), originalKeys)
        let manager = try XCTUnwrap(rewindows[0]["tabManager"] as? [String: Any])
        XCTAssertNotNil(manager["workspaces"])
    }

    func testRenamedTabPropertiesKeepTheirOnDiskKeysAcrossDecodeAndEncode() throws {
        func collectKeys(_ value: Any, into keys: inout Set<String>) {
            if let dict = value as? [String: Any] {
                for (key, child) in dict {
                    keys.insert(key)
                    collectKeys(child, into: &keys)
                }
            } else if let array = value as? [Any] {
                for child in array { collectKeys(child, into: &keys) }
            }
        }

        let encoded = try JSONEncoder().encode(makeSnapshot(version: SessionSnapshotSchema.currentVersion))
        var originalKeys = Set<String>()
        collectKeys(try JSONSerialization.jsonObject(with: encoded), into: &originalKeys)

        // The tab properties were persisted as panels; those keys are the on-disk contract.
        for onDisk in ["panels", "panelIds"] {  // non-optional, so always encoded
            XCTAssertTrue(originalKeys.contains(onDisk), "missing on-disk key \(onDisk)")
        }
        for renamed in ["tabs", "tabIds"] {
            XCTAssertFalse(originalKeys.contains(renamed), "renamed property leaked into the file as \(renamed)")
        }

        let decoded = try JSONDecoder().decode(AppSessionSnapshot.self, from: encoded)
        var reencodedKeys = Set<String>()
        collectKeys(try JSONSerialization.jsonObject(with: try JSONEncoder().encode(decoded)), into: &reencodedKeys)
        XCTAssertEqual(reencodedKeys, originalKeys)

        // Areas were persisted as panes: the layout leaf keeps its "pane" key and a pre-rename file still decodes.
        XCTAssertTrue(originalKeys.contains("pane"), "missing on-disk key pane")
        XCTAssertFalse(originalKeys.contains("area"), "renamed vocabulary leaked into the file as area")
        let legacyLeaf = Data(#"{"type":"pane","pane":{"panelIds":[]}}"#.utf8)
        guard case .pane(let leaf) = try JSONDecoder().decode(SessionWorkspaceLayoutSnapshot.self, from: legacyLeaf) else {
            return XCTFail("a legacy pane leaf did not decode as a leaf")
        }
        XCTAssertTrue(leaf.panelIds.isEmpty)
    }

    private func makeSnapshot(version: Int) -> AppSessionSnapshot {
        let workspace = SessionWorkspaceSnapshot(
            id: UUID(),
            processTitle: "Terminal",
            customTitle: "Restored",
            customColor: nil,
            isPinned: true,
            currentDirectory: "/tmp",
            focusedPanelId: nil,
            layout: .pane(SessionAreaLayoutSnapshot(panelIds: [], selectedPanelId: nil)),
            panels: [],
            statusEntries: [],
            logEntries: [],
            progress: nil,
            gitBranch: nil
        )

        let workspaceManager = SessionWorkspaceManagerSnapshot(
            selectedWorkspaceIndex: 0,
            workspaces: [workspace]
        )

        let window = SessionWindowSnapshot(
            frame: SessionRectSnapshot(x: 10, y: 20, width: 900, height: 700),
            display: SessionDisplaySnapshot(
                displayID: 42,
                frame: SessionRectSnapshot(x: 0, y: 0, width: 1920, height: 1200),
                visibleFrame: SessionRectSnapshot(x: 0, y: 25, width: 1920, height: 1175)
            ),
            workspaceManager: workspaceManager,
            sidebar: SessionSidebarSnapshot(isVisible: true, selection: .tabs, width: 240)
        )

        return AppSessionSnapshot(
            version: version,
            createdAt: Date().timeIntervalSince1970,
            windows: [window]
        )
    }

    private func makeSnapshotWithShape(
        workspaceCount: Int,
        surfacesPerWorkspace: Int,
        titlePrefix: String
    ) -> AppSessionSnapshot {
        var snapshot = makeSnapshot(version: SessionSnapshotSchema.currentVersion)
        let template = snapshot.windows[0].workspaceManager.workspaces[0]
        let workspaces = (0..<workspaceCount).map { workspaceIndex -> SessionWorkspaceSnapshot in
            var workspace = template
            workspace.id = UUID()
            workspace.customTitle = "\(titlePrefix) \(workspaceIndex)"
            let panels = (0..<surfacesPerWorkspace).map { panelIndex -> SessionPanelSnapshot in
                let id = UUID()
                return SessionPanelSnapshot(
                    id: id,
                    type: .terminal,
                    title: "Terminal \(panelIndex)",
                    customTitle: nil,
                    directory: "/tmp",
                    isPinned: false,
                    isManuallyUnread: false,
                    gitBranch: nil,
                    listeningPorts: [],
                    ttyName: nil,
                    terminal: nil,
                    browser: nil,
                    markdown: nil,
                    metadata: nil,
                    metadataSources: nil
                )
            }
            workspace.panels = panels
            let panelIds = panels.map(\.id)
            workspace.layout = .pane(SessionAreaLayoutSnapshot(
                panelIds: panelIds,
                selectedPanelId: panelIds.first
            ))
            return workspace
        }
        snapshot.windows[0].workspaceManager.workspaces = workspaces
        snapshot.windows[0].workspaceManager.selectedWorkspaceIndex = workspaces.isEmpty ? nil : 0
        return snapshot
    }

    private func fileNumber(for fileURL: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        return try XCTUnwrap(attributes[.systemFileNumber] as? Int)
    }
}

final class SocketListenerAcceptPolicyTests: XCTestCase {
    func testAcceptErrorClassificationBucketsExpectedErrnos() {
        XCTAssertEqual(
            TerminalController.acceptErrorClassification(errnoCode: EINTR),
            "immediate_retry"
        )
        XCTAssertEqual(
            TerminalController.acceptErrorClassification(errnoCode: ECONNABORTED),
            "immediate_retry"
        )
        XCTAssertEqual(
            TerminalController.acceptErrorClassification(errnoCode: EMFILE),
            "resource_pressure"
        )
        XCTAssertEqual(
            TerminalController.acceptErrorClassification(errnoCode: ENOMEM),
            "resource_pressure"
        )
        XCTAssertEqual(
            TerminalController.acceptErrorClassification(errnoCode: EBADF),
            "fatal"
        )
        XCTAssertEqual(
            TerminalController.acceptErrorClassification(errnoCode: EINVAL),
            "fatal"
        )
    }

    func testAcceptErrorPolicySignalsRearmOnlyForFatalErrors() {
        XCTAssertTrue(TerminalController.shouldRearmListenerForAcceptError(errnoCode: EBADF))
        XCTAssertTrue(TerminalController.shouldRearmListenerForAcceptError(errnoCode: ENOTSOCK))
        XCTAssertFalse(TerminalController.shouldRearmListenerForAcceptError(errnoCode: EMFILE))
        XCTAssertFalse(TerminalController.shouldRearmListenerForAcceptError(errnoCode: EINTR))
    }

    func testAcceptErrorPolicyRearmsAfterPersistentFailures() {
        XCTAssertFalse(TerminalController.shouldRearmForConsecutiveAcceptFailures(consecutiveFailures: 0))
        XCTAssertFalse(TerminalController.shouldRearmForConsecutiveAcceptFailures(consecutiveFailures: 49))
        XCTAssertTrue(TerminalController.shouldRearmForConsecutiveAcceptFailures(consecutiveFailures: 50))
        XCTAssertTrue(TerminalController.shouldRearmForConsecutiveAcceptFailures(consecutiveFailures: 120))
    }

    func testAcceptFailureBackoffIsExponentialAndCapped() {
        XCTAssertEqual(
            TerminalController.acceptFailureBackoffMilliseconds(consecutiveFailures: 0),
            0
        )
        XCTAssertEqual(
            TerminalController.acceptFailureBackoffMilliseconds(consecutiveFailures: 1),
            10
        )
        XCTAssertEqual(
            TerminalController.acceptFailureBackoffMilliseconds(consecutiveFailures: 2),
            20
        )
        XCTAssertEqual(
            TerminalController.acceptFailureBackoffMilliseconds(consecutiveFailures: 6),
            320
        )
        XCTAssertEqual(
            TerminalController.acceptFailureBackoffMilliseconds(consecutiveFailures: 12),
            5_000
        )
        XCTAssertEqual(
            TerminalController.acceptFailureBackoffMilliseconds(consecutiveFailures: 50),
            5_000
        )
    }

    func testAcceptFailureRearmDelayAppliesMinimumThrottle() {
        XCTAssertEqual(
            TerminalController.acceptFailureRearmDelayMilliseconds(consecutiveFailures: 0),
            100
        )
        XCTAssertEqual(
            TerminalController.acceptFailureRearmDelayMilliseconds(consecutiveFailures: 1),
            100
        )
        XCTAssertEqual(
            TerminalController.acceptFailureRearmDelayMilliseconds(consecutiveFailures: 2),
            100
        )
        XCTAssertEqual(
            TerminalController.acceptFailureRearmDelayMilliseconds(consecutiveFailures: 6),
            320
        )
        XCTAssertEqual(
            TerminalController.acceptFailureRearmDelayMilliseconds(consecutiveFailures: 12),
            5_000
        )
    }

    func testAcceptFailureRecoveryActionResumesAfterDelayForTransientErrors() {
        XCTAssertEqual(
            TerminalController.acceptFailureRecoveryAction(
                errnoCode: EPROTO,
                consecutiveFailures: 1
            ),
            .resumeAfterDelay(delayMs: 10)
        )
        XCTAssertEqual(
            TerminalController.acceptFailureRecoveryAction(
                errnoCode: EMFILE,
                consecutiveFailures: 3
            ),
            .resumeAfterDelay(delayMs: 40)
        )
    }

    func testAcceptFailureRecoveryActionRearmsForFatalAndPersistentFailures() {
        XCTAssertEqual(
            TerminalController.acceptFailureRecoveryAction(
                errnoCode: EBADF,
                consecutiveFailures: 1
            ),
            .rearmAfterDelay(delayMs: 100)
        )
        XCTAssertEqual(
            TerminalController.acceptFailureRecoveryAction(
                errnoCode: EPROTO,
                consecutiveFailures: 50
            ),
            .rearmAfterDelay(delayMs: 5_000)
        )
    }

    func testAcceptFailureBreadcrumbSamplingPrefersEarlyAndPowerOfTwoMilestones() {
        XCTAssertTrue(TerminalController.shouldEmitAcceptFailureBreadcrumb(consecutiveFailures: 1))
        XCTAssertTrue(TerminalController.shouldEmitAcceptFailureBreadcrumb(consecutiveFailures: 2))
        XCTAssertTrue(TerminalController.shouldEmitAcceptFailureBreadcrumb(consecutiveFailures: 3))
        XCTAssertFalse(TerminalController.shouldEmitAcceptFailureBreadcrumb(consecutiveFailures: 5))
        XCTAssertTrue(TerminalController.shouldEmitAcceptFailureBreadcrumb(consecutiveFailures: 8))
        XCTAssertFalse(TerminalController.shouldEmitAcceptFailureBreadcrumb(consecutiveFailures: 9))
        XCTAssertTrue(TerminalController.shouldEmitAcceptFailureBreadcrumb(consecutiveFailures: 16))
    }

    func testAcceptLoopCleanupUnlinkPolicySkipsDuringListenerStartup() {
        XCTAssertFalse(
            TerminalController.shouldUnlinkSocketPathAfterAcceptLoopCleanup(
                pathMatches: true,
                isRunning: false,
                activeGeneration: 0,
                listenerStartInProgress: true
            )
        )
        XCTAssertFalse(
            TerminalController.shouldUnlinkSocketPathAfterAcceptLoopCleanup(
                pathMatches: false,
                isRunning: false,
                activeGeneration: 0,
                listenerStartInProgress: false
            )
        )
        XCTAssertFalse(
            TerminalController.shouldUnlinkSocketPathAfterAcceptLoopCleanup(
                pathMatches: true,
                isRunning: true,
                activeGeneration: 7,
                listenerStartInProgress: false
            )
        )
        XCTAssertTrue(
            TerminalController.shouldUnlinkSocketPathAfterAcceptLoopCleanup(
                pathMatches: true,
                isRunning: false,
                activeGeneration: 0,
                listenerStartInProgress: false
            )
        )
    }
}

/// C11-211: the per-connection command loop runs on a dedicated thread whose root
/// autorelease pool only drains when the thread exits. These tests drive
/// `TerminalController.serveCommandLines` over a socketpair on such a thread, the
/// way `handleClient` does in production.
final class SocketClientCommandLoopTests: XCTestCase {
    private final class Tracker: NSObject {}

    /// Weak reference readable from the test thread while the loop thread writes it.
    private final class WeakBox: @unchecked Sendable {
        private let lock = NSLock()
        private weak var value: Tracker?
        func set(_ tracker: Tracker) { lock.lock(); value = tracker; lock.unlock() }
        var isAlive: Bool { lock.lock(); defer { lock.unlock() }; return value != nil }
    }

    private var fds: [Int32] = [-1, -1]
    private var loopDone: XCTestExpectation!

    override func setUp() {
        super.setUp()
        fds = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
    }

    override func tearDown() {
        for fd in fds where fd >= 0 { close(fd) }
        super.tearDown()
    }

    /// Starts the command loop on a detached thread, like the accept loop does.
    private func startLoop(respond: @escaping (String) -> String) {
        let serverFD = fds[1]
        let done = expectation(description: "command loop exits")
        loopDone = done
        Thread.detachNewThread {
            TerminalController.serveCommandLines(
                socket: serverFD,
                shouldContinue: { true },
                respond: respond
            )
            done.fulfill()
        }
    }

    private func send(_ text: String) {
        let bytes = Array(text.utf8)
        XCTAssertEqual(write(fds[0], bytes, bytes.count), bytes.count)
    }

    private func readLine() -> String? {
        var line: [UInt8] = []
        var byte: UInt8 = 0
        while read(fds[0], &byte, 1) == 1 {
            if byte == UInt8(ascii: "\n") { return String(decoding: line, as: UTF8.self) }
            line.append(byte)
        }
        return nil
    }

    private func closeClientAndWaitForLoopExit() {
        close(fds[0])
        fds[0] = -1
        wait(for: [loopDone], timeout: 10)
    }

    func testCommandAutoreleasedObjectsAreReleasedWhileConnectionStaysOpen() {
        let box = WeakBox()
        startLoop { command in
            let tracker = Tracker()
            box.set(tracker)
            // Hand the only other reference to the current autorelease pool, the
            // same way JSONSerialization and bridged strings leave debris there.
            _ = Unmanaged.passRetained(tracker).autorelease()
            return "ok:\(command)"
        }

        send("ping\n")
        XCTAssertEqual(readLine(), "ok:ping")

        // The response is written before the pool pops, so allow the loop thread
        // a moment. Without a per-command pool the tracker lives until the client
        // disconnects, which here is never during the wait.
        let deadline = Date().addingTimeInterval(2)
        while box.isAlive && Date() < deadline { usleep(1_000) }
        XCTAssertFalse(box.isAlive, "autoreleased object outlived its command on a held connection")

        closeClientAndWaitForLoopExit()
    }

    func testFramesTrimsAndSkipsBlankLinesAcrossReads() {
        startLoop { "echo:\($0)" }

        send("one\n\n   two  \nthr")
        XCTAssertEqual(readLine(), "echo:one")
        XCTAssertEqual(readLine(), "echo:two")
        send("ee\n")
        XCTAssertEqual(readLine(), "echo:three")

        closeClientAndWaitForLoopExit()
    }

    func testMultibyteUTF8AcrossReadBoundariesAndMultipleFrames() {
        startLoop { "echo:\($0)" }

        // The 4095-byte read ceiling bisects the first three-byte character;
        // subsequent boundaries fall inside the repeated multibyte payload.
        let body = String(repeating: "a", count: 4094) + String(repeating: "界🙂é", count: 4096)
        send(body + "\nnext\n")
        XCTAssertEqual(readLine(), "echo:" + body)
        XCTAssertEqual(readLine(), "echo:next")

        closeClientAndWaitForLoopExit()
    }
}

/// B189: exercise the production writer with real kernel backpressure, not a
/// mocked short-write sequence. No app or live CLI listener is involved.
final class SocketResponseWriteTests: XCTestCase {
    /// Bounds only a stalled writer or reader. A loaded host can stretch the
    /// 1 KB-buffer transfers below past the production five-second budget.
    private static let backstop: TimeInterval = 10

    private var fds: [Int32] = [-1, -1]
    private var activeWriter: WriterState?

    private final class WriterState: @unchecked Sendable {
        let lock = NSLock()
        let completion = DispatchGroup()
        var thread: pthread_t?
        var succeeded = false
        var elapsed: TimeInterval = 0

        func read() -> (pthread_t?, Bool, TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            return (thread, succeeded, elapsed)
        }
    }

    override func setUpWithError() throws {
        fds = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        XCTAssertTrue(TerminalController.configureAcceptedClientSocket(fds[1]))
        var size: Int32 = 1024
        XCTAssertEqual(setsockopt(fds[1], SOL_SOCKET, SO_SNDBUF, &size,
                                 socklen_t(MemoryLayout<Int32>.size)), 0)
    }

    override func tearDown() {
        guard stopWriter() else {
            // Never recycle a descriptor while an unjoined writer might still
            // use it. This failure intentionally leaks this pair until exit.
            fds = [-1, -1]
            super.tearDown()
            return
        }
        for fd in fds where fd >= 0 { close(fd) }
        super.tearDown()
    }

    @discardableResult
    private func stopWriter() -> Bool {
        guard let state = activeWriter else { return true }
        if state.completion.wait(timeout: .now()) != .success {
            // Shut down the writer endpoint itself, not just the reader: a
            // kernel send blocked for space must be woken before descriptors close.
            for fd in fds where fd >= 0 { shutdown(fd, SHUT_RDWR) }
            guard state.completion.wait(timeout: .now() + .seconds(2)) == .success else {
                XCTFail("socket writer did not exit after cancellation; descriptors retained")
                return false
            }
        }
        activeWriter = nil
        return true
    }

    private func startWriter(
        _ response: String,
        timeout: TimeInterval = TerminalController.defaultSocketResponseWriteTimeout
    ) -> (WriterState, XCTestExpectation) {
        let state = WriterState()
        activeWriter = state
        state.completion.enter()
        let done = expectation(description: "socket writer finishes")
        let server = fds[1]
        Thread.detachNewThread {
            defer { state.completion.leave() }
            state.lock.lock()
            state.thread = pthread_self()
            state.lock.unlock()
            let start = DispatchTime.now().uptimeNanoseconds
            let succeeded = TerminalController.writeSocketResponse(response, to: server, timeout: timeout)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
            state.lock.lock()
            state.succeeded = succeeded
            state.elapsed = elapsed
            state.lock.unlock()
            // Like handleClient's close, mark EOF after the transport result.
            shutdown(server, SHUT_WR)
            done.fulfill()
        }
        return (state, done)
    }

    private func drain(chunkSize: Int, delay: useconds_t) -> Data {
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        // Outlasts the writers' own backstop, so a stalled writer reports itself.
        let deadline = DispatchTime.now() + Self.backstop * 2
        while DispatchTime.now() < deadline {
            var descriptor = pollfd(fd: fds[0], events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { break }
            if ready == 0 { continue }
            let count = recv(fds[0], &buffer, buffer.count, MSG_DONTWAIT)
            if count == 0 { return received }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                break
            }
            received.append(contentsOf: buffer[..<count])
            if delay > 0 { usleep(delay) }
        }
        XCTFail("client did not reach EOF within the test deadline")
        stopWriter()
        return received
    }

    func testShortWritesDeliverCompleteUnicodeFrameExactlyOnce() {
        let response = String(repeating: "terminal-λ-🌲", count: 8192)
        let (state, done) = startWriter(response, timeout: Self.backstop)
        let received = drain(chunkSize: 1024, delay: 1_000)
        wait(for: [done], timeout: Self.backstop)
        XCTAssertTrue(state.read().1)
        XCTAssertEqual(received, Data((response + "\n").utf8))
        XCTAssertEqual(fcntl(fds[1], F_GETFL) & O_NONBLOCK, 0, "writer did not restore blocking reads")
    }

    func testDefaultSocketResponseWriteTimeoutIsFiveSeconds() {
        XCTAssertEqual(TerminalController.defaultSocketResponseWriteTimeout, 5)
    }

    func testIncrementalProgressDoesNotRestartInjectedWriteDeadline() {
        let timeout: TimeInterval = 0.3
        let response = String(repeating: "x", count: 1_048_576)
        let (state, done) = startWriter(response, timeout: timeout)
        let received = drain(chunkSize: 512, delay: 5_000)
        wait(for: [done], timeout: Self.backstop)
        let (_, succeeded, elapsed) = state.read()
        XCTAssertFalse(succeeded)
        // A deadline that progress restarted would let the whole frame through,
        // which the two assertions on success and the terminator catch.
        XCTAssertGreaterThanOrEqual(elapsed, timeout * 0.8)
        // The injected deadline, not the default one: a writer that ignored it
        // would also fail without a terminator, but only at the default.
        XCTAssertLessThan(elapsed, TerminalController.defaultSocketResponseWriteTimeout)
        // Keep backpressure, but assert the deadline and frame terminator rather
        // than reader throughput, which varies with parallel worker load.
        XCTAssertFalse(received.contains(UInt8(ascii: "\n")))
        XCTAssertEqual(fcntl(fds[1], F_GETFL) & O_NONBLOCK, 0, "failed writer did not restore blocking reads")
    }

    func testPeerCloseReturnsFailureWithoutSIGPIPE() {
        close(fds[0])
        fds[0] = -1
        let start = DispatchTime.now().uptimeNanoseconds
        XCTAssertFalse(TerminalController.writeSocketResponse("reply", to: fds[1]))
        // Under the five-second write budget: a writer that waited it out still fails.
        XCTAssertLessThan(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000, 4)
    }

    func testFailedReplyStopsBeforeNextQueuedCommand() {
        let commands = Array("first\nsecond\n".utf8)
        XCTAssertEqual(write(fds[0], commands, commands.count), commands.count)
        close(fds[0])
        fds[0] = -1
        var handled: [String] = []
        TerminalController.serveCommandLines(socket: fds[1], shouldContinue: { true }) { command in
            handled.append(command)
            return "reply"
        }
        XCTAssertEqual(handled, ["first"])
    }

    func testInterruptedBackpressureWaitStillCompletesFrame() {
        // Target only the writer pthread, restoring the process handler after it
        // exits. The small buffer fills while this test initially leaves it unread.
        var handler = sigaction()
        handler.__sigaction_u.__sa_handler = { _ in }
        sigemptyset(&handler.sa_mask)
        handler.sa_flags = 0
        var previous = sigaction()
        guard sigaction(SIGUSR2, &handler, &previous) == 0 else {
            XCTFail("could not install writer interruption handler")
            return
        }
        defer { _ = sigaction(SIGUSR2, &previous, nil) }

        let response = String(repeating: "interrupted-λ", count: 8192)
        let (state, done) = startWriter(response, timeout: Self.backstop)
        let deadline = DispatchTime.now() + Self.backstop
        while state.read().0 == nil && DispatchTime.now() < deadline { usleep(1_000) }
        // The writer's first bytes reaching this end mean it is inside the
        // frame; the 1 KB buffer then holds it in its backpressure wait.
        var firstBytes = pollfd(fd: fds[0], events: Int16(POLLIN), revents: 0)
        while poll(&firstBytes, 1, Int32(Self.backstop * 1000)) < 0 && errno == EINTR {}
        if let thread = state.read().0 {
            // Several, 10 ms apart, so one lands while the writer is inside its
            // backpressure wait and not only on its way there.
            for _ in 0..<10 {
                XCTAssertEqual(pthread_kill(thread, SIGUSR2), 0)
                usleep(10_000)
            }
        } else {
            XCTFail("writer thread did not start")
        }
        let received = drain(chunkSize: 1024, delay: 1_000)
        wait(for: [done], timeout: Self.backstop)
        XCTAssertTrue(state.read().1)
        XCTAssertEqual(received, Data((response + "\n").utf8))
    }
}

final class SidebarDragFailsafePolicyTests: XCTestCase {
    func testRequestsClearWhenMonitorStartsAfterMouseRelease() {
        XCTAssertTrue(
            SidebarDragFailsafePolicy.shouldRequestClearWhenMonitoringStarts(
                isLeftMouseButtonDown: false
            )
        )
        XCTAssertFalse(
            SidebarDragFailsafePolicy.shouldRequestClearWhenMonitoringStarts(
                isLeftMouseButtonDown: true
            )
        )
    }

    func testRequestsClearForLeftMouseUpEventsOnly() {
        XCTAssertTrue(
            SidebarDragFailsafePolicy.shouldRequestClear(
                forMouseEventType: .leftMouseUp
            )
        )
        XCTAssertFalse(
            SidebarDragFailsafePolicy.shouldRequestClear(
                forMouseEventType: .leftMouseDragged
            )
        )
    }
}

final class SidebarHorizontalScrollWorkspaceStepperTests: XCTestCase {
    private func wheel(
        _ stepper: inout SidebarHorizontalScrollWorkspaceStepper,
        dx: CGFloat,
        dy: CGFloat = 0,
        precise: Bool = false,
        at time: TimeInterval
    ) -> SidebarHorizontalScrollWorkspaceStepper.Outcome {
        stepper.handle(deltaX: dx, deltaY: dy, hasPreciseDeltas: precise, phase: [], momentumPhase: [], timestamp: time)
    }

    private func gesture(
        _ stepper: inout SidebarHorizontalScrollWorkspaceStepper,
        dx: CGFloat,
        dy: CGFloat = 0,
        phase: NSEvent.Phase,
        momentum: NSEvent.Phase = [],
        at time: TimeInterval
    ) -> SidebarHorizontalScrollWorkspaceStepper.Outcome {
        stepper.handle(deltaX: dx, deltaY: dy, hasPreciseDeltas: true, phase: phase, momentumPhase: momentum, timestamp: time)
    }

    func testVerticalWheelPassesThrough() {
        var stepper = SidebarHorizontalScrollWorkspaceStepper()
        XCTAssertEqual(wheel(&stepper, dx: 0, dy: -3, at: 0), .passThrough)
        XCTAssertEqual(wheel(&stepper, dx: 1, dy: -3, at: 0.2), .passThrough)
    }

    func testWheelNotchStepsOneWorkspaceEachWay() {
        var stepper = SidebarHorizontalScrollWorkspaceStepper()
        XCTAssertEqual(wheel(&stepper, dx: -1, at: 0), .consume(step: 1))
        XCTAssertEqual(wheel(&stepper, dx: 1, at: 0.5), .consume(step: -1))
    }

    func testFastWheelSpinIsRateLimited() {
        var stepper = SidebarHorizontalScrollWorkspaceStepper()
        XCTAssertEqual(wheel(&stepper, dx: -1, at: 0), .consume(step: 1))
        XCTAssertEqual(wheel(&stepper, dx: -4, at: 0.02), .consume(step: 0))
        XCTAssertEqual(wheel(&stepper, dx: -1, at: 0.05), .consume(step: 0))
        XCTAssertEqual(wheel(&stepper, dx: -1, at: 0.1), .consume(step: 1))
    }

    func testResetClearsTheWheelRateLimit() {
        var stepper = SidebarHorizontalScrollWorkspaceStepper()
        XCTAssertEqual(wheel(&stepper, dx: -1, at: 0), .consume(step: 1))
        stepper.reset()
        XCTAssertEqual(wheel(&stepper, dx: -1, at: 0.02), .consume(step: 1))
    }

    func testSmoothWheelAccumulatesPointsBeforeStepping() {
        var stepper = SidebarHorizontalScrollWorkspaceStepper()
        XCTAssertEqual(wheel(&stepper, dx: -20, precise: true, at: 0), .consume(step: 0))
        XCTAssertEqual(wheel(&stepper, dx: -20, precise: true, at: 0.01), .consume(step: 1))
    }

    func testWheelPauseDiscardsPartialAccumulation() {
        var stepper = SidebarHorizontalScrollWorkspaceStepper()
        XCTAssertEqual(wheel(&stepper, dx: -20, precise: true, at: 0), .consume(step: 0))
        XCTAssertEqual(wheel(&stepper, dx: -20, precise: true, at: 1), .consume(step: 0))
    }

    func testHorizontalSwipeStepsOnceAndSwallowsItsTailAndMomentum() {
        var stepper = SidebarHorizontalScrollWorkspaceStepper()
        XCTAssertEqual(gesture(&stepper, dx: 0, phase: .mayBegin, at: 0), .passThrough)
        XCTAssertEqual(gesture(&stepper, dx: 20, dy: 2, phase: .began, at: 0.01), .consume(step: 0))
        XCTAssertEqual(gesture(&stepper, dx: 30, phase: .changed, at: 0.02), .consume(step: -1))
        XCTAssertEqual(gesture(&stepper, dx: 200, phase: .changed, at: 0.03), .consume(step: 0))
        XCTAssertEqual(gesture(&stepper, dx: 0, phase: .ended, at: 0.04), .consume(step: 0))
        XCTAssertEqual(gesture(&stepper, dx: 80, phase: [], momentum: .began, at: 0.05), .consume(step: 0))
    }

    func testVerticalSwipeStaysVerticalEvenIfItDriftsSideways() {
        var stepper = SidebarHorizontalScrollWorkspaceStepper()
        XCTAssertEqual(gesture(&stepper, dx: 1, dy: -10, phase: .began, at: 0), .passThrough)
        XCTAssertEqual(gesture(&stepper, dx: -60, dy: -2, phase: .changed, at: 0.01), .passThrough)
        XCTAssertEqual(gesture(&stepper, dx: -40, dy: -1, phase: [], momentum: .changed, at: 0.02), .passThrough)
    }

    func testEachSwipeStepsAgain() {
        var stepper = SidebarHorizontalScrollWorkspaceStepper()
        XCTAssertEqual(gesture(&stepper, dx: -40, phase: .began, at: 0), .consume(step: 1))
        XCTAssertEqual(gesture(&stepper, dx: 0, phase: .ended, at: 0.01), .consume(step: 0))
        XCTAssertEqual(gesture(&stepper, dx: -40, phase: .began, at: 0.3), .consume(step: 1))
    }
}
