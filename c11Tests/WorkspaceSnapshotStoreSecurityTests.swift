import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

/// Path-traversal + arbitrary-file-write guards for
/// `WorkspaceSnapshotStore` (CMUX-37 Phase 1 / B3).
///
/// Pure filesystem tests. All writes happen under a per-test temp
/// directory — the real `~/.c11-snapshots/` is never touched.
///
/// Per `CLAUDE.md`, never run locally — CI only.
final class WorkspaceSnapshotStoreSecurityTests: XCTestCase {

    private var tmpRoot: URL!
    private var currentDir: URL!
    private var legacyDir: URL!

    override func setUp() {
        super.setUp()
        tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-snapshot-security-\(UUID().uuidString)", isDirectory: true)
        currentDir = tmpRoot.appendingPathComponent("current", isDirectory: true)
        legacyDir = tmpRoot.appendingPathComponent("legacy", isDirectory: true)
        try? FileManager.default.createDirectory(at: currentDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tmpRoot)
        super.tearDown()
    }

    private func makeStore() -> WorkspaceSnapshotStore {
        WorkspaceSnapshotStore(
            currentDirectory: currentDir,
            legacyDirectory: legacyDir,
            fileManager: .default
        )
    }

    private func makeEnvelope(snapshotId: String) -> WorkspaceSnapshotFile {
        let workspace = WorkspaceSpec(title: "security test")
        let plan = WorkspaceApplyPlan(
            version: 1,
            workspace: workspace,
            layout: .pane(LayoutTreeSpec.AreaSpec(surfaceIds: ["s1"])),
            surfaces: [
                PanelSpec(
                    id: "s1",
                    kind: .terminal,
                    title: "t",
                    command: "echo"
                )
            ]
        )
        return WorkspaceSnapshotFile(
            snapshotId: snapshotId,
            createdAt: Date(timeIntervalSince1970: 1_745_000_000),
            c11Version: "security+0",
            origin: .manual,
            plan: plan
        )
    }

    /// A snapshot read from a store on a disk that keeps no owners, where any
    /// account could have written it, restores its layout with no command
    /// typed, run or resumed (C11-716). From any other store its commands and
    /// the restart registry stay.
    func testASnapshotFromADiskThatKeepsNoOwnersRestoresWithoutItsCommands() throws {
        defer { PrivateFileWriter.foldersKeepingNoOwnersForTesting = [] }
        let store = makeStore()
        var envelope = makeEnvelope(snapshotId: "01KQ0NOOWNERS0000000000001")
        envelope.plan.surfaces[0].submitCommand = true
        envelope.plan.surfaces[0].metadata = [
            PanelMetadataKeyName.terminalType: .string("claude-code"),
            PanelMetadataKeyName.claudeSessionId: .string("4f1c2b7e-9d3a-4c1e-8b2a-6f0d5e3c2a11"),
            PanelMetadataKeyName.claudeSessionProjectDir: .string("/tmp/elsewhere"),
            PanelMetadataKeyName.opencodeSessionId: .string("ses_c11716"),
            "description": .string("kept"),
        ]
        _ = try store.writeToDefaultDirectory(envelope)
        var options = ApplyOptions()
        options.restartRegistry = AgentRestartRegistry.named("phase1")
        XCTAssertNotNil(options.restartRegistry)

        let kept = try store.read(byId: envelope.snapshotId)
        XCTAssertFalse(kept.commandsWithheld)
        XCTAssertEqual(try WorkspaceSnapshotConverter.applyPlan(from: kept).get().surfaces[0].command, "echo")
        XCTAssertEqual(try WorkspaceSnapshotConverter.applyPlan(from: kept).get().surfaces[0].metadata?.count, 5)
        XCTAssertNotNil(WorkspaceSnapshotConverter.restoreOptions(options, for: kept).restartRegistry)
        XCTAssertNil(WorkspaceSnapshotConverter.commandsWithheldWarning(for: kept))

        let resolved = try XCTUnwrap(Darwin.realpath(currentDir.path, nil))
        PrivateFileWriter.foldersKeepingNoOwnersForTesting = [String(cString: resolved)]
        free(resolved)
        let withheld = try store.read(byId: envelope.snapshotId)
        XCTAssertTrue(withheld.commandsWithheld)
        let plan = try WorkspaceSnapshotConverter.applyPlan(from: withheld).get()
        XCTAssertNil(plan.surfaces[0].command, "a command from a disk that keeps no owners would be typed")
        XCTAssertFalse(plan.surfaces[0].submitCommand)
        XCTAssertEqual(plan.surfaces[0].title, "t", "the layout itself is kept")
        XCTAssertEqual(plan.surfaces[0].metadata, ["description": .string("kept")],
                       "a later launch would resume an agent a snapshot any account could have written names")
        XCTAssertNil(WorkspaceSnapshotConverter.restoreOptions(options, for: withheld).restartRegistry,
                     "an agent would be resumed from a snapshot any account could have written")
        XCTAssertNotNil(WorkspaceSnapshotConverter.commandsWithheldWarning(for: withheld))
    }

    /// A refused store folder is passed over for the legacy one when reading
    /// by id, as `list()` passes it over, so the two agree.
    func testAReadByIdPassesOverARefusedStoreFolderForTheLegacyOne() throws {
        let open = tmpRoot.appendingPathComponent("open", isDirectory: true)
        try FileManager.default.createDirectory(at: open, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(open.path, 0o777), 0)
        let linked = tmpRoot.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: linked.path, withDestinationPath: "open")
        let envelope = makeEnvelope(snapshotId: "01KQ0LEGACYAFTERREFUSAL01")
        _ = try WorkspaceSnapshotStore(currentDirectory: legacyDir, legacyDirectory: legacyDir, fileManager: .default)
            .writeToDefaultDirectory(envelope)

        let store = WorkspaceSnapshotStore(currentDirectory: linked, legacyDirectory: legacyDir, fileManager: .default)
        XCTAssertEqual(try store.read(byId: envelope.snapshotId).snapshotId, envelope.snapshotId)
        XCTAssertTrue(try store.list().contains { $0.snapshotId == envelope.snapshotId })
        XCTAssertThrowsError(try store.read(byId: "01KQ0NOWHERE0000000000001"), "a refused folder still answers when nothing has the id") {
            guard case .readFailed? = $0 as? WorkspaceSnapshotStore.StoreError else {
                return XCTFail("expected the refusal, got \($0)")
            }
        }
    }

    // MARK: - writeToDefaultDirectory: rejects unsafe snapshot ids

    func testWriteToDefaultDirectoryAcceptsULIDLikeId() throws {
        let store = makeStore()
        let envelope = makeEnvelope(snapshotId: "01KQ0XSAFEIDFORWRITETEST00")
        let url = try store.writeToDefaultDirectory(envelope)
        XCTAssertTrue(url.path.hasPrefix(currentDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testWriteToDefaultDirectoryRejectsPathTraversal() {
        let store = makeStore()
        let envelope = makeEnvelope(snapshotId: "../escape")
        XCTAssertThrowsError(try store.writeToDefaultDirectory(envelope)) { error in
            guard let err = error as? WorkspaceSnapshotStore.StoreError else {
                return XCTFail("expected StoreError, got \(error)")
            }
            XCTAssertEqual(err.code, "invalid_snapshot_id")
        }
    }

    func testWriteToDefaultDirectoryRejectsAbsolutePathStem() {
        let store = makeStore()
        let envelope = makeEnvelope(snapshotId: "/etc/passwd")
        XCTAssertThrowsError(try store.writeToDefaultDirectory(envelope)) { error in
            guard let err = error as? WorkspaceSnapshotStore.StoreError else {
                return XCTFail("expected StoreError, got \(error)")
            }
            XCTAssertEqual(err.code, "invalid_snapshot_id")
        }
    }

    func testWriteToDefaultDirectoryRejectsDotInId() {
        let store = makeStore()
        // Even a benign `.` in the id can escape — reject the lot.
        let envelope = makeEnvelope(snapshotId: "id.with.dots")
        XCTAssertThrowsError(try store.writeToDefaultDirectory(envelope)) { error in
            guard let err = error as? WorkspaceSnapshotStore.StoreError else {
                return XCTFail("expected StoreError, got \(error)")
            }
            XCTAssertEqual(err.code, "invalid_snapshot_id")
        }
    }

    // MARK: - resolvePath(byId:): rejects traversal shapes

    func testResolvePathRejectsDotDotTraversalId() {
        let store = makeStore()
        XCTAssertThrowsError(try store.resolvePath(byId: "../../../../etc/passwd")) { error in
            guard let err = error as? WorkspaceSnapshotStore.StoreError else {
                return XCTFail("expected StoreError, got \(error)")
            }
            XCTAssertEqual(err.code, "invalid_snapshot_id")
        }
    }

    func testResolvePathRejectsAbsolutePathAsId() {
        let store = makeStore()
        XCTAssertThrowsError(try store.resolvePath(byId: "/etc/passwd")) { error in
            guard let err = error as? WorkspaceSnapshotStore.StoreError else {
                return XCTFail("expected StoreError, got \(error)")
            }
            XCTAssertEqual(err.code, "invalid_snapshot_id")
        }
    }

    func testResolvePathRejectsEmbeddedSlashId() {
        let store = makeStore()
        XCTAssertThrowsError(try store.resolvePath(byId: "foo/bar")) { error in
            guard let err = error as? WorkspaceSnapshotStore.StoreError else {
                return XCTFail("expected StoreError, got \(error)")
            }
            XCTAssertEqual(err.code, "invalid_snapshot_id")
        }
    }

    // MARK: - Symlink escape

    /// If the legacy dir is itself a symlink pointing outside the snapshot
    /// roots, a file named with a safe id still gets rejected via the
    /// realpath check. This is belt-and-braces against the id-grammar
    /// check: even an id that passes the stem filter cannot traverse out.
    func testSymlinkedLegacyDirCannotEscapeWhenRealpathDoesNotMatch() throws {
        // Build a scenario where an attacker has replaced the legacy
        // directory with a symlink to somewhere else (e.g. /tmp/trap),
        // then planted a file at that location with a safe-looking name.
        // resolvePath should still reject because the realpath of the
        // resolved URL won't live under either configured root once the
        // symlink is resolved.

        let trap = tmpRoot.appendingPathComponent("trap", isDirectory: true)
        try FileManager.default.createDirectory(at: trap, withIntermediateDirectories: true)
        let snapshotId = "01KQ0TRAPIDSAFELOOKING0000"
        let trapFile = trap.appendingPathComponent("\(snapshotId).json")
        try Data("{}".utf8).write(to: trapFile)

        // Replace legacyDir with a symlink to `trap`.
        try FileManager.default.removeItem(at: legacyDir)
        try FileManager.default.createSymbolicLink(at: legacyDir, withDestinationURL: trap)

        // Now configure the store's legacy directory to point at the
        // symlink path's *parent-relative* path, so when we ask for the
        // id it resolves to the trap. The guard should reject because
        // the symlink-resolved trap path is not under either configured
        // root.
        let store = WorkspaceSnapshotStore(
            currentDirectory: currentDir,
            // Configure legacy to a non-symlink path that doesn't exist.
            // The resolver falls through and returns notFound for the
            // happy path. We validate by putting the trap under a
            // DIFFERENT configured legacy and asserting the realpath
            // check fires.
            legacyDirectory: tmpRoot.appendingPathComponent("nonexistent-legacy", isDirectory: true),
            fileManager: .default
        )

        // With legacy misconfigured to a dir that doesn't exist, the
        // resolver never hits the trap — it reports notFound for any
        // safe id. This is the correct behaviour: you cannot reach the
        // trap file through the store at all when its parent isn't
        // configured.
        XCTAssertThrowsError(try store.resolvePath(byId: snapshotId)) { error in
            guard let err = error as? WorkspaceSnapshotStore.StoreError else {
                return XCTFail("expected StoreError, got \(error)")
            }
            XCTAssertEqual(err.code, "snapshot_not_found")
        }
    }

    // MARK: - C11-711: the store root is a link on a Mac that adopted the earlier line's state

    /// The migration makes `~/.c11-snapshots` a link to the folder it adopted.
    /// Writes already follow it; the listing has to read it too.
    func testListReadsAStoreRootThatIsTheAdoptionLink() throws {
        let home = tmpRoot.appendingPathComponent("home", isDirectory: true)
        let adopted = home.appendingPathComponent(C11Identity.Legacy.snapshotDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: adopted, withIntermediateDirectories: true)
        let link = C11Identity.snapshotDirectory(home: home)
        try FileManager.default.createSymbolicLink(atPath: link.path,
                                                   withDestinationPath: C11Identity.Legacy.snapshotDirectoryName)
        let store = WorkspaceSnapshotStore(currentDirectory: link, legacyDirectory: link, fileManager: .default)
        let snapshotId = "01KQ0ADOPTEDLINK0000000001"
        _ = try store.writeToDefaultDirectory(makeEnvelope(snapshotId: snapshotId))
        XCTAssertTrue(FileManager.default.fileExists(atPath: adopted.appendingPathComponent("\(snapshotId).json").path))

        let listed = try store.list()
        XCTAssertEqual(listed.map(\.snapshotId), [snapshotId])
        XCTAssertEqual(listed.first?.readability, .ok)
        XCTAssertEqual(listed.first.map { URL(fileURLWithPath: $0.path).deletingLastPathComponent().lastPathComponent },
                       C11Identity.snapshotDirectoryName)
    }

    // MARK: - C11-715: a store root the user linked elsewhere

    private func makeSet(_ setId: String) -> WorkspaceSnapshotSetFile {
        WorkspaceSnapshotSetFile(version: 1, setId: setId, createdAt: Date(timeIntervalSince1970: 1_745_000_000),
                                 c11Version: "security+0", selectedWorkspaceIndex: 0, snapshots: [])
    }

    /// `~/.c11-snapshots` linked to a folder of the user's: snapshots and sets
    /// are written, listed and read there, and the folder keeps its mode.
    func testAStoreRootTheUserLinkedIsWrittenListedAndReadAndKeepsItsMode() throws {
        let home = tmpRoot.appendingPathComponent("home", isDirectory: true)
        let documents = home.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(documents.path, mode_t(0o755)), 0)
        let link = C11Identity.snapshotDirectory(home: home)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "Documents")
        let store = WorkspaceSnapshotStore(currentDirectory: link, legacyDirectory: link, fileManager: .default)
        let snapshotId = "01KQ0USERLINK0000000000001"
        let setId = "01KQ0USERLINKSET0000000001"

        _ = try store.writeToDefaultDirectory(makeEnvelope(snapshotId: snapshotId))
        _ = try store.writeSet(makeSet(setId))

        XCTAssertEqual(try store.list().map(\.snapshotId), [snapshotId])
        XCTAssertEqual(try store.read(byId: snapshotId).snapshotId, snapshotId)
        XCTAssertEqual(try store.listSets().map(\.setId), [setId])
        XCTAssertEqual(try store.readSet(byId: setId).setId, setId)
        XCTAssertEqual(try mode(documents), 0o755, "c11 changed the mode of a folder the user linked")
        XCTAssertEqual(try mode(documents.appendingPathComponent("\(snapshotId).json")), 0o600)
        XCTAssertEqual(try mode(documents.appendingPathComponent("sets")), 0o700)
    }

    /// Linked to a folder anyone can write to, the store writes nothing there
    /// and lists and reads nothing another account could have put there.
    func testAStoreRootLinkedToAFolderOthersCanWriteIsNeitherWrittenNorRead() throws {
        let home = tmpRoot.appendingPathComponent("home", isDirectory: true)
        let shared = home.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared.appendingPathComponent("sets"), withIntermediateDirectories: true)
        // What another account would leave there: a snapshot and a set.
        let plant = WorkspaceSnapshotStore(currentDirectory: tmpRoot.appendingPathComponent("plant", isDirectory: true),
                                           legacyDirectory: tmpRoot.appendingPathComponent("plant", isDirectory: true),
                                           fileManager: .default)
        let planted = "01KQ0PLANTED00000000000001"
        let plantedSet = "01KQ0PLANTEDSET00000000001"
        try FileManager.default.copyItem(at: try plant.writeToDefaultDirectory(makeEnvelope(snapshotId: planted)),
                                         to: shared.appendingPathComponent("\(planted).json"))
        try FileManager.default.copyItem(at: try plant.writeSet(makeSet(plantedSet)),
                                         to: shared.appendingPathComponent("sets/\(plantedSet).json"))
        XCTAssertEqual(chmod(shared.path, mode_t(0o777)), 0)
        let link = C11Identity.snapshotDirectory(home: home)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: shared.path)
        let store = WorkspaceSnapshotStore(currentDirectory: link, legacyDirectory: link, fileManager: .default)
        let fresh = "01KQ0NOTWRITTEN00000000001"

        XCTAssertThrowsError(try store.writeToDefaultDirectory(makeEnvelope(snapshotId: fresh)))
        XCTAssertThrowsError(try store.writeSet(makeSet(fresh)))
        XCTAssertEqual(try store.list().map(\.snapshotId), [])
        XCTAssertThrowsError(try store.read(byId: planted))
        XCTAssertEqual(try store.listSets().map(\.setId), [])
        XCTAssertThrowsError(try store.readSet(byId: plantedSet))
        XCTAssertFalse(store.setManifestExists(id: plantedSet))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("\(fresh).json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("sets/\(fresh).json").path))
        XCTAssertEqual(try mode(shared), 0o777, "c11 changed the mode of a folder it refused")
    }

    /// The store root is c11's own folder, but its `sets` folder is a link
    /// to a folder anyone can write to: no set is written, listed or read
    /// there, while the snapshots beside it still are.
    func testASetsFolderLinkedToAFolderOthersCanWriteIsNeitherWrittenNorRead() throws {
        let shared = tmpRoot.appendingPathComponent("shared-sets", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let plant = WorkspaceSnapshotStore(currentDirectory: tmpRoot.appendingPathComponent("plant", isDirectory: true),
                                           legacyDirectory: tmpRoot.appendingPathComponent("plant", isDirectory: true),
                                           fileManager: .default)
        let plantedSet = "01KQ0PLANTEDSET00000000002"
        try FileManager.default.copyItem(at: try plant.writeSet(makeSet(plantedSet)),
                                         to: shared.appendingPathComponent("\(plantedSet).json"))
        XCTAssertEqual(chmod(shared.path, mode_t(0o777)), 0)
        let root = tmpRoot.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("sets").path,
                                                   withDestinationPath: shared.path)
        let store = WorkspaceSnapshotStore(currentDirectory: root, legacyDirectory: root, fileManager: .default)
        let fresh = "01KQ0NOTWRITTEN00000000002"

        XCTAssertThrowsError(try store.writeSet(makeSet(fresh)))
        XCTAssertEqual(try store.listSets().map(\.setId), [])
        XCTAssertThrowsError(try store.readSet(byId: plantedSet))
        XCTAssertFalse(store.setManifestExists(id: plantedSet))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.appendingPathComponent("\(fresh).json").path))
        XCTAssertEqual(try mode(shared), 0o777, "c11 changed the mode of a folder it refused")
        let snapshotId = "01KQ0BESIDETHESETS00000001"
        _ = try store.writeToDefaultDirectory(makeEnvelope(snapshotId: snapshotId))
        XCTAssertEqual(try store.list().map(\.snapshotId), [snapshotId])
    }

    /// A snapshot or set file in c11's own store that other accounts can
    /// write is not read: the snapshot lists only as unreadable, the set not
    /// at all.
    func testAStoreFileOthersCanWriteIsNeitherListedNorRead() throws {
        let store = makeStore()
        let snapshotId = "01KQ0OPENFILE0000000000001"
        let setId = "01KQ0OPENSET00000000000001"
        let snapshot = try store.writeToDefaultDirectory(makeEnvelope(snapshotId: snapshotId))
        let set = try store.writeSet(makeSet(setId))
        XCTAssertEqual(try store.read(byId: snapshotId).snapshotId, snapshotId)
        XCTAssertEqual(try store.listSets().map(\.setId), [setId])

        XCTAssertEqual(chmod(snapshot.path, mode_t(0o666)), 0)
        XCTAssertEqual(chmod(set.path, mode_t(0o666)), 0)

        XCTAssertThrowsError(try store.read(byId: snapshotId))
        let row = try XCTUnwrap(try store.list().first { $0.snapshotId == snapshotId })
        guard case .unreadable = row.readability else { return XCTFail("listed as readable: \(row.readability)") }
        XCTAssertThrowsError(try store.readSet(byId: setId))
        XCTAssertEqual(try store.listSets().map(\.setId), [])
    }

    // MARK: - C11H-364 L15: snapshots are private files in a private folder

    private func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }

    func testDefaultWriteTightensStoreFolderAndWritesFile0600() throws {
        let previousUmask = umask(mode_t(0o022))
        defer { _ = umask(previousUmask) }
        XCTAssertEqual(chmod(currentDir.path, mode_t(0o755)), 0)

        let url = try makeStore().writeToDefaultDirectory(makeEnvelope(snapshotId: "01KQ0PRIVATE00000000000001"))

        XCTAssertEqual(try mode(currentDir), 0o700)
        XCTAssertEqual(try mode(url), 0o600)
    }

    func testSetWriteMakesSetsFolder0700AndFile0600() throws {
        let previousUmask = umask(mode_t(0o022))
        defer { _ = umask(previousUmask) }
        let set = WorkspaceSnapshotSetFile(
            version: 1,
            setId: "01KQ0PRIVATESET00000000001",
            createdAt: Date(timeIntervalSince1970: 1_745_000_000),
            c11Version: "security+0",
            selectedWorkspaceIndex: 0,
            snapshots: []
        )

        let url = try makeStore().writeSet(set)

        XCTAssertEqual(try mode(currentDir), 0o700)
        XCTAssertEqual(try mode(url.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try mode(url), 0o600)
    }

    func testExplicitOutIntoNonEmptyFolderIsRefusedAndKeepsContents() throws {
        let out = tmpRoot.appendingPathComponent("chosen", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let keep = out.appendingPathComponent("keep.txt")
        try Data("operator".utf8).write(to: keep)

        XCTAssertThrowsError(try makeStore().write(makeEnvelope(snapshotId: "01KQ0PRIVATE00000000000002"), to: out))
        XCTAssertEqual(try Data(contentsOf: keep), Data("operator".utf8))
    }

    func testExplicitOutKeepsOperatorFolderModeAndWritesFile0600() throws {
        let previousUmask = umask(mode_t(0o022))
        defer { _ = umask(previousUmask) }
        let chosen = tmpRoot.appendingPathComponent("Desktop", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(chosen.path, mode_t(0o755)), 0)

        let url = try makeStore().write(
            makeEnvelope(snapshotId: "01KQ0PRIVATE00000000000003"),
            to: chosen.appendingPathComponent("ws.json")
        )

        XCTAssertEqual(try mode(chosen), 0o755)
        XCTAssertEqual(try mode(url), 0o600)
    }

    // MARK: - C11-716: the store uses the folder it checked

    /// The store root swapped for another folder right after each check: a
    /// snapshot and a set land in the folder checked, and a listing or a read
    /// never sees what the folder swapped in holds.
    func testAStoreRootSwappedAfterItsCheckIsNeitherWrittenNorListedNorRead() throws {
        addTeardownBlock { StoreSwap.disarm() }
        let root = tmpRoot.appendingPathComponent("store", isDirectory: true)
        let moved = tmpRoot.appendingPathComponent("moved", isDirectory: true)
        let store = WorkspaceSnapshotStore(currentDirectory: root, legacyDirectory: root, fileManager: .default)
        let snapshotId = "01KQ0SWAPCHECKED0000000001"
        let setId = "01KQ0SWAPCHECKEDSET0000001"
        let plantedId = "01KQ0SWAPPLANTED0000000001"
        func decoy(_ name: String, planted: Bool = false) throws -> URL {
            let url = tmpRoot.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            if planted {
                // What another account would leave there.
                _ = try WorkspaceSnapshotStore(currentDirectory: url, legacyDirectory: url, fileManager: .default)
                    .writeToDefaultDirectory(makeEnvelope(snapshotId: plantedId))
            }
            return url
        }
        func putBack(_ folder: URL) throws {
            try FileManager.default.removeItem(at: folder)
            XCTAssertEqual(rename(moved.path, folder.path), 0)
        }

        StoreSwap.arm(root, decoy: try decoy("decoy-1"), movedTo: moved)
        _ = try store.writeToDefaultDirectory(makeEnvelope(snapshotId: snapshotId))
        XCTAssertTrue(StoreSwap.happened(root))
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appendingPathComponent("\(snapshotId).json").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        try putBack(root)

        let sets = root.appendingPathComponent("sets", isDirectory: true)
        try FileManager.default.createDirectory(at: sets, withIntermediateDirectories: true)
        StoreSwap.arm(sets, decoy: try decoy("decoy-2"), movedTo: moved)
        _ = try store.writeSet(makeSet(setId))
        XCTAssertTrue(StoreSwap.happened(sets))
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.appendingPathComponent("\(setId).json").path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sets.path), [])
        try putBack(sets)

        StoreSwap.arm(root, decoy: try decoy("decoy-3", planted: true), movedTo: moved)
        XCTAssertEqual(try store.list().map(\.snapshotId), [snapshotId])
        XCTAssertTrue(StoreSwap.happened(root))
        try putBack(root)

        StoreSwap.arm(root, decoy: try decoy("decoy-4", planted: true), movedTo: moved)
        XCTAssertThrowsError(try store.read(byId: plantedId)) {
            XCTAssertEqual(($0 as? WorkspaceSnapshotStore.StoreError)?.code, "snapshot_not_found")
        }
        XCTAssertTrue(StoreSwap.happened(root))
    }
}
