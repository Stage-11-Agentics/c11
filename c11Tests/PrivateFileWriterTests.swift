import Darwin
import Foundation
import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

final class PrivateFileWriterTests: XCTestCase {
    private var sandbox: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("PrivateFileWriterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        StoreSwap.disarm()
        PrivateFileWriter.foldersKeepingNoOwnersForTesting = []
        if let sandbox { try FileManager.default.removeItem(at: sandbox) }
    }

    func testFreshWriteUses0600With022Umask() throws {
        let destination = sandbox.appendingPathComponent("fresh.json")
        let bytes = Data("private state".utf8)
        let previousUmask = umask(mode_t(0o022))
        defer { _ = umask(previousUmask) }

        try PrivateFileWriter.write(bytes, to: destination)

        XCTAssertEqual(try permissions(destination), 0o600)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }

    func testWriteReplacesExisting0644FileWith0600File() throws {
        let destination = sandbox.appendingPathComponent("existing.json")
        try Data("old state".utf8).write(to: destination)
        XCTAssertEqual(chmod(destination.path, mode_t(0o644)), 0)

        let bytes = Data("new state".utf8)
        try PrivateFileWriter.write(bytes, to: destination)

        XCTAssertEqual(try permissions(destination), 0o600)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }

    func testWriteReplacesSymlinkWithoutChangingItsTarget() throws {
        let destination = sandbox.appendingPathComponent("state.json")
        let target = sandbox.appendingPathComponent("outside.json")
        let targetBytes = Data("outside state".utf8)
        try targetBytes.write(to: target)
        XCTAssertEqual(chmod(target.path, mode_t(0o644)), 0)
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: target)

        let bytes = Data("private replacement".utf8)
        try PrivateFileWriter.write(bytes, to: destination)

        XCTAssertEqual(try fileType(destination), mode_t(S_IFREG))
        XCTAssertEqual(try permissions(destination), 0o600)
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        XCTAssertEqual(try permissions(target), 0o644)
        XCTAssertEqual(try Data(contentsOf: target), targetBytes)
    }

    func testWriteToMissingParentThrows() {
        let destination = sandbox.appendingPathComponent("missing/state.json")
        XCTAssertThrowsError(try PrivateFileWriter.write(Data("state".utf8), to: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.deletingLastPathComponent().path))
    }

    func testWriteOverDirectoryThrowsAndRemovesTemporaryFile() throws {
        let destination = sandbox.appendingPathComponent("directory", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        XCTAssertThrowsError(try PrivateFileWriter.write(Data("state".utf8), to: destination))

        let names = try FileManager.default.contentsOfDirectory(atPath: sandbox.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".c11-state.") && $0.hasSuffix(".tmp") })
    }

    func testWriteSupportsLongDestinationBasename() throws {
        let destination = sandbox.appendingPathComponent(String(repeating: "s", count: 240))
        let bytes = Data("private state".utf8)

        try PrivateFileWriter.write(bytes, to: destination)

        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        XCTAssertEqual(try permissions(destination), 0o600)
    }

    func testWriteClearsInheritedAllowACL() throws {
        let fixtureDirectory = sandbox.appendingPathComponent("acl-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureDirectory, withIntermediateDirectories: true)
        let directoryACL = try makeACL("everyone allow read,file_inherit", on: fixtureDirectory)
        defer { acl_free(UnsafeMutableRawPointer(directoryACL)) }
        XCTAssertEqual(acl_set_file(sandbox.path, ACL_TYPE_EXTENDED, directoryACL), 0)

        let probe = sandbox.appendingPathComponent(".c11-state.probe.tmp")
        let descriptor = try PrivateFileWriter.openPrivateTemporaryFile(at: probe)
        defer {
            Darwin.close(descriptor)
            unlink(probe.path)
        }
        errno = 0
        let descriptorACL = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED)
        if let descriptorACL {
            acl_free(UnsafeMutableRawPointer(descriptorACL))
            XCTFail("temporary file inherited an extended ACL at creation")
        } else {
            XCTAssertEqual(errno, ENOENT)
        }

        let destination = sandbox.appendingPathComponent("inherited.json")
        try PrivateFileWriter.write(Data("private state".utf8), to: destination)

        errno = 0
        let writtenACL = acl_get_file(destination.path, ACL_TYPE_EXTENDED)
        if let writtenACL {
            acl_free(UnsafeMutableRawPointer(writtenACL))
            XCTFail("written state file retained an extended ACL")
        } else {
            XCTAssertEqual(errno, ENOENT)
        }
    }

    func testAllowACLOnReadableFileIsRefused() throws {
        let source = sandbox.appendingPathComponent("acl-readable.json")
        try Data("{}".utf8).write(to: source)
        XCTAssertEqual(chmod(source.path, mode_t(0o644)), 0)
        let aclFixture = sandbox.appendingPathComponent("acl-fixture.json")
        try Data("{}".utf8).write(to: aclFixture)
        let allowACL = try makeACL("everyone allow write", on: aclFixture)
        defer { acl_free(UnsafeMutableRawPointer(allowACL)) }
        XCTAssertEqual(acl_set_file(source.path, ACL_TYPE_EXTENDED, allowACL), 0)

        XCTAssertThrowsError(try PrivateFileWriter.readPrivateFile(at: source, maxBytes: 1024)) { error in
            XCTAssertEqual(error as? PrivateFileWriter.ReadError, .unsafeFile)
        }
    }

    func testOwnerOwned0644FileLoads() throws {
        let source = sandbox.appendingPathComponent("readable.json")
        let bytes = Data("{\"cookies\":[]}".utf8)
        try bytes.write(to: source)
        XCTAssertEqual(chmod(source.path, mode_t(0o644)), 0)

        XCTAssertEqual(try PrivateFileWriter.readPrivateFile(at: source, maxBytes: 1024), bytes)
    }

    func testGroupOrOtherWritableFileIsRefused() throws {
        let source = sandbox.appendingPathComponent("writable.json")
        try Data("{}".utf8).write(to: source)
        XCTAssertEqual(chmod(source.path, mode_t(0o666)), 0)

        XCTAssertThrowsError(try PrivateFileWriter.readPrivateFile(at: source, maxBytes: 1024)) { error in
            XCTAssertEqual(error as? PrivateFileWriter.ReadError, .unsafeFile)
        }
    }

    func testFileOverReadLimitIsRefused() throws {
        let source = sandbox.appendingPathComponent("large.json")
        try Data(repeating: 0x61, count: 33).write(to: source)

        XCTAssertThrowsError(try PrivateFileWriter.readPrivateFile(at: source, maxBytes: 32)) { error in
            XCTAssertEqual(error as? PrivateFileWriter.ReadError, .tooLarge)
        }
    }

    func testFIFOIsRefusedPromptly() throws {
        let source = sandbox.appendingPathComponent("state.fifo")
        XCTAssertEqual(mkfifo(source.path, mode_t(0o600)), 0)
        let start = ProcessInfo.processInfo.systemUptime

        XCTAssertThrowsError(try PrivateFileWriter.readPrivateFile(at: source, maxBytes: 1024)) { error in
            XCTAssertEqual(error as? PrivateFileWriter.ReadError, .unsafeFile)
        }

        // A backstop: an open that waited for a writer would never return.
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 10)
    }

    func testSymlinkLoadIsRefused() throws {
        let target = sandbox.appendingPathComponent("target.json")
        let link = sandbox.appendingPathComponent("link.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertThrowsError(try PrivateFileWriter.readPrivateFile(at: link, maxBytes: 1024)) { error in
            XCTAssertEqual(error as? PrivateFileWriter.ReadError, .unsafeFile)
        }
    }

    // MARK: - C11H-364: private folders, store writes, operator copies

    func testEnsurePrivateDirectoryCreatesMissingFolders0700() throws {
        let previousUmask = umask(mode_t(0o022))
        defer { _ = umask(previousUmask) }
        let folder = sandbox.appendingPathComponent("a/b/store", isDirectory: true)

        try PrivateFileWriter.ensurePrivateDirectory(at: folder)

        XCTAssertEqual(try permissions(folder), 0o700)
        XCTAssertEqual(try permissions(sandbox.appendingPathComponent("a/b", isDirectory: true)), 0o700)
    }

    func testEnsurePrivateDirectoryTightensExisting0755Folder() throws {
        let folder = sandbox.appendingPathComponent("loose", isDirectory: true)
        XCTAssertEqual(mkdir(folder.path, mode_t(0o755)), 0)
        XCTAssertEqual(chmod(folder.path, mode_t(0o755)), 0)

        try PrivateFileWriter.ensurePrivateDirectory(at: folder)

        XCTAssertEqual(try permissions(folder), 0o700)
    }

    func testEnsurePrivateDirectoryRefusesSymlinkAndLeavesItsTarget() throws {
        let target = sandbox.appendingPathComponent("elsewhere", isDirectory: true)
        XCTAssertEqual(mkdir(target.path, mode_t(0o755)), 0)
        XCTAssertEqual(chmod(target.path, mode_t(0o755)), 0)
        let link = sandbox.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertThrowsError(try PrivateFileWriter.ensurePrivateDirectory(at: link)) { error in
            XCTAssertEqual(error as? PrivateFileWriter.DirectoryError, .unsafeDirectory(link.standardizedFileURL.path))
        }
        XCTAssertEqual(try permissions(target), 0o755)
    }

    /// c11's migration leaves `~/.c11-snapshots` as its own link to the folder
    /// it adopted. That folder is c11's, so a store write still tightens it.
    func testTheMigrationsOwnStoreRootLinkIsFollowedAndItsFolderTightened() throws {
        let home = try makeHome()
        let adopted = try looseFolder(home.appendingPathComponent(C11Identity.Legacy.snapshotDirectoryName))
        let link = C11Identity.snapshotDirectory(home: home)
        try FileManager.default.createSymbolicLink(atPath: link.path,
                                                   withDestinationPath: C11Identity.Legacy.snapshotDirectoryName)

        try PrivateFileWriter.ensurePrivateStoreDirectory(at: link.appendingPathComponent("sets"), storeRoot: link)

        XCTAssertEqual(try permissions(adopted), 0o700)
        XCTAssertEqual(try permissions(adopted.appendingPathComponent("sets")), 0o700)
        XCTAssertEqual(try fileType(link), mode_t(S_IFLNK), "the link stays a link")
        // Judged for another account, the link is not that account's, so it
        // is not the migration's link either, and is refused as a link.
        XCTAssertThrowsError(try PrivateFileWriter.ensurePrivateStoreDirectory(
            at: link, storeRoot: link, expectedOwner: getuid() &+ 1)) {
            XCTAssertEqual($0 as? PrivateFileWriter.DirectoryError, .unsafeLinkedFolder(link.path))
        }
    }

    // MARK: - C11-715: a store folder the user linked elsewhere

    /// `~/.c11` linked to a folder of the user's: the hook state is written
    /// there 0600, and the folder keeps the mode the user gave it.
    func testAStoreRootTheUserLinkedIsWrittenThroughAndKeepsItsMode() throws {
        let home = try makeHome()
        let documents = try looseFolder(home.appendingPathComponent("Documents"))
        let root = home.appendingPathComponent(C11Identity.runtimeDirectoryName, isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: root.path, withDestinationPath: "Documents")
        let store = C11Identity.claudeHookStateFile(home: home)

        try PrivateFileWriter.writePrivateStore(Data("{}".utf8), to: store)

        XCTAssertEqual(try Data(contentsOf: documents.appendingPathComponent(store.lastPathComponent)), Data("{}".utf8))
        XCTAssertEqual(try permissions(documents.appendingPathComponent(store.lastPathComponent)), 0o600)
        XCTAssertEqual(try permissions(documents), 0o755, "c11 changed the mode of a folder the user linked")
        XCTAssertEqual(try fileType(root), mode_t(S_IFLNK))
    }

    /// Below a link of the user's, a folder already there is the user's too
    /// (`~/Documents/sets`): it keeps its mode. One c11 makes there is 0700.
    func testAFolderUnderTheUsersLinkKeepsItsModeAndOneC11MakesIs0700() throws {
        let home = try makeHome()
        let documents = try looseFolder(home.appendingPathComponent("Documents"))
        let sets = try looseFolder(documents.appendingPathComponent("sets"))
        let root = C11Identity.snapshotDirectory(home: home)
        try FileManager.default.createSymbolicLink(atPath: root.path, withDestinationPath: "Documents")

        try PrivateFileWriter.ensurePrivateStoreDirectory(at: root.appendingPathComponent("sets/new"), storeRoot: root)

        XCTAssertEqual(try permissions(sets), 0o755, "c11 changed the mode of a folder under the user's link")
        XCTAssertEqual(try permissions(sets.appendingPathComponent("new")), 0o700)
        XCTAssertEqual(try permissions(documents), 0o755)
    }

    /// A folder another account could put files in is refused, not fixed:
    /// writable by everyone, by the group, or through an allow ACL.
    func testAStoreRootLinkedToAFolderOthersCanWriteIsRefused() throws {
        let home = try makeHome()
        for (index, mode) in [mode_t(0o777), mode_t(0o775)].enumerated() {
            let shared = try looseFolder(home.appendingPathComponent("shared-\(index)"), mode: mode)
            try assertStoreRootRefused(linkedTo: shared, "mode \(String(mode, radix: 8))")
            XCTAssertEqual(try permissions(shared), Int(mode), "c11 changed the mode of a folder it refused")
        }
    }

    func testAStoreRootLinkedToAFolderWithAnAllowACLIsRefused() throws {
        let home = try makeHome()
        let shared = try looseFolder(home.appendingPathComponent("acl-shared"))
        let acl = try makeACL("everyone allow add_file", on: shared)
        acl_free(UnsafeMutableRawPointer(acl))
        try assertStoreRootRefused(linkedTo: shared, "an allow ACL")
        XCTAssertEqual(try permissions(shared), 0o755)
    }

    /// A folder another account owns (here root's `/usr`) is refused before
    /// anything is attempted there.
    func testAStoreRootLinkedToAnotherUsersFolderIsRefused() throws {
        try XCTSkipIf(getuid() == 0, "root owns the folder used here")
        let theirs = URL(fileURLWithPath: "/usr", isDirectory: true)
        var info = stat()
        XCTAssertEqual(stat(theirs.path, &info), 0)
        XCTAssertNotEqual(info.st_uid, getuid())
        XCTAssertEqual(info.st_mode & mode_t(0o022), 0, "the folder must be refused for its owner alone")
        try assertStoreRootRefused(linkedTo: theirs, "another account's folder")
    }

    /// A link below the store root is judged like one at the root, and a link
    /// that leads nowhere is refused the same way.
    func testALinkBelowTheStoreRootIsJudgedLikeOneAtTheRoot() throws {
        let home = try makeHome()
        let root = try looseFolder(C11Identity.snapshotDirectory(home: home))
        let elsewhere = try looseFolder(home.appendingPathComponent("elsewhere"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("sets").path,
                                                   withDestinationPath: elsewhere.path)

        try PrivateFileWriter.ensurePrivateStoreDirectory(at: root.appendingPathComponent("sets/new"), storeRoot: root)

        XCTAssertEqual(try permissions(root), 0o700, "c11's own store root is tightened")
        XCTAssertEqual(try permissions(elsewhere), 0o755, "c11 changed the mode of a folder the user linked")
        XCTAssertEqual(try permissions(elsewhere.appendingPathComponent("new")), 0o700)

        let shared = try looseFolder(home.appendingPathComponent("shared"), mode: 0o777)
        let open = root.appendingPathComponent("open")
        try FileManager.default.createSymbolicLink(atPath: open.path, withDestinationPath: shared.path)
        XCTAssertThrowsError(try PrivateFileWriter.ensurePrivateStoreDirectory(
            at: open.appendingPathComponent("x"), storeRoot: root)) {
            XCTAssertEqual($0 as? PrivateFileWriter.DirectoryError, .unsafeLinkedFolder(open.path))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: shared.path), [])
        XCTAssertEqual(try permissions(shared), 0o777)

        let dangling = root.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(atPath: dangling.path, withDestinationPath: "nowhere")
        XCTAssertThrowsError(try PrivateFileWriter.ensurePrivateStoreDirectory(at: dangling, storeRoot: root)) {
            XCTAssertEqual($0 as? PrivateFileWriter.DirectoryError, .unsafeLinkedFolder(dangling.path))
        }
    }

    /// The user's link leads through a link another account owns: that
    /// account, not the user, decides where it goes, so it is not trusted.
    /// A test cannot make another account's link, so lstat reports one.
    func testALinkThatLeadsThroughAnotherAccountsLinkIsNotTrusted() throws {
        let home = try makeHome()
        _ = try looseFolder(home.appendingPathComponent("Documents"))
        let hop = home.appendingPathComponent("hop")
        try FileManager.default.createSymbolicLink(atPath: hop.path, withDestinationPath: "Documents")
        let root = home.appendingPathComponent(C11Identity.runtimeDirectoryName)
        try FileManager.default.createSymbolicLink(atPath: root.path, withDestinationPath: "hop")
        // Matched by name: the walk meets it under the temporary folder's
        // real path (/private/var/...), not the one the test holds.
        let theirs: (String) -> stat? = { path in
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            if (path as NSString).lastPathComponent == hop.lastPathComponent { info.st_uid = getuid() &+ 1 }
            return info
        }

        XCTAssertTrue(PrivateFileWriter.linksOnTheWayAreTrusted(root.path, owner: getuid()), "the user's own chain")
        XCTAssertFalse(PrivateFileWriter.linksOnTheWayAreTrusted(root.path, owner: getuid(), inspect: theirs))
        XCTAssertNoThrow(try PrivateFileWriter.verifyFolderOthersCannotWrite(at: root, followLink: true))
        XCTAssertThrowsError(try PrivateFileWriter.verifyFolderOthersCannotWrite(
            at: root, followLink: true, inspect: theirs)) {
            XCTAssertEqual($0 as? PrivateFileWriter.DirectoryError, .unsafeLinkedFolder(root.path))
        }
        XCTAssertTrue(PrivateFileWriter.linksOnTheWayAreTrusted("/tmp", owner: getuid()), "root's links are the system's")
        XCTAssertFalse(PrivateFileWriter.linksOnTheWayAreTrusted(home.appendingPathComponent("missing").path, owner: getuid()))
    }

    /// On a volume that ignores ownership, owner and mode say nothing, so a
    /// folder there is used as it is: not refused for its mode, not changed.
    func testOnAVolumeThatIgnoresOwnershipALinkedFolderIsUsedAsItIs() throws {
        let home = try makeHome()
        let external = try looseFolder(home.appendingPathComponent("external"), mode: 0o777)
        let root = home.appendingPathComponent(C11Identity.runtimeDirectoryName)
        try FileManager.default.createSymbolicLink(atPath: root.path, withDestinationPath: "external")

        XCTAssertThrowsError(try PrivateFileWriter.verifyFolderOthersCannotWrite(
            at: root, followLink: true, volumeIgnoresOwnership: { _ in false }))
        XCTAssertNoThrow(try PrivateFileWriter.verifyFolderOthersCannotWrite(
            at: root, followLink: true, volumeIgnoresOwnership: { _ in true }))
        XCTAssertEqual(try permissions(external), 0o777)
        // The test's own folder is on a volume that keeps owners.
        let descriptor = open(sandbox.path, O_RDONLY | O_DIRECTORY)
        defer { Darwin.close(descriptor) }
        XCTAssertFalse(PrivateFileWriter.volumeIgnoresOwnership(descriptor))
    }

    /// Under the user's link, a folder already there that others can write
    /// to is refused like the link's own folder would be, for writes and reads.
    func testAFolderOthersCanWriteUnderTheUsersLinkIsRefused() throws {
        let home = try makeHome()
        let documents = try looseFolder(home.appendingPathComponent("Documents"))
        let sets = try looseFolder(documents.appendingPathComponent("sets"), mode: 0o777)
        let root = C11Identity.snapshotDirectory(home: home)
        try FileManager.default.createSymbolicLink(atPath: root.path, withDestinationPath: "Documents")
        let linkedSets = root.appendingPathComponent("sets")

        XCTAssertThrowsError(try PrivateFileWriter.ensurePrivateStoreDirectory(
            at: linkedSets.appendingPathComponent("new"), storeRoot: root)) {
            XCTAssertEqual($0 as? PrivateFileWriter.DirectoryError, .unsafeLinkedFolder(linkedSets.path))
        }
        XCTAssertFalse(PrivateFileWriter.storeFolderIsReadable(linkedSets, storeRoot: root))
        XCTAssertTrue(PrivateFileWriter.storeFolderIsReadable(root, storeRoot: root))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: sets.path), [])
        XCTAssertEqual(try permissions(sets), 0o777)
        XCTAssertEqual(try permissions(documents), 0o755)
    }

    /// The store walk itself, on a volume that keeps no owners: through the
    /// user's link nothing is judged by mode and nothing is changed.
    func testOnAVolumeThatIgnoresOwnershipTheStoreWalkJudgesAndChangesNothing() throws {
        let home = try makeHome()
        let external = try looseFolder(home.appendingPathComponent("external"), mode: 0o777)
        let sets = try looseFolder(external.appendingPathComponent("sets"), mode: 0o777)
        let root = C11Identity.snapshotDirectory(home: home)
        try FileManager.default.createSymbolicLink(atPath: root.path, withDestinationPath: "external")
        let ownerless: (Int32) -> Bool = { _ in true }

        XCTAssertFalse(PrivateFileWriter.storeFolderIsReadable(root.appendingPathComponent("sets"), storeRoot: root))
        try PrivateFileWriter.ensurePrivateStoreDirectory(
            at: root.appendingPathComponent("sets/new"), storeRoot: root, volumeIgnoresOwnership: ownerless)
        XCTAssertTrue(PrivateFileWriter.storeFolderIsReadable(
            root.appendingPathComponent("sets/new"), storeRoot: root, volumeIgnoresOwnership: ownerless))
        XCTAssertEqual(try permissions(external), 0o777)
        XCTAssertEqual(try permissions(sets), 0o777)
    }

    /// Links resolve the way the system resolves them: a relative target from
    /// the link's own folder, `..` from where a link led, an absolute target
    /// from the top, a trailing slash ignored, and a loop is no path at all.
    func testLinkChainsAreFollowedTheWayTheSystemFollowsThem() throws {
        let home = try makeHome()
        _ = try looseFolder(home.appendingPathComponent("Documents"))
        _ = try looseFolder(home.appendingPathComponent("sub"))
        func link(_ name: String, _ target: String) throws -> String {
            let path = home.appendingPathComponent(name).path
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
            return path
        }
        func theirs(_ name: String) -> (String) -> stat? {
            { path in
                var info = stat()
                guard lstat(path, &info) == 0 else { return nil }
                if (path as NSString).lastPathComponent == name { info.st_uid = getuid() &+ 1 }
                return info
            }
        }
        _ = try link("sub/back", "..")
        let throughParent = try link("viaParent", "sub/back/Documents")
        XCTAssertEqual(URL(fileURLWithPath: throughParent).resolvingSymlinksInPath().lastPathComponent, "Documents")
        XCTAssertTrue(PrivateFileWriter.linksOnTheWayAreTrusted(throughParent, owner: getuid()))
        XCTAssertFalse(PrivateFileWriter.linksOnTheWayAreTrusted(throughParent, owner: getuid(), inspect: theirs("back")))

        _ = try link("mid", home.appendingPathComponent("Documents").path)
        let throughAbsolute = try link("viaAbsolute", "mid")
        XCTAssertTrue(PrivateFileWriter.linksOnTheWayAreTrusted(throughAbsolute, owner: getuid()))
        XCTAssertFalse(PrivateFileWriter.linksOnTheWayAreTrusted(throughAbsolute, owner: getuid(), inspect: theirs("mid")))

        XCTAssertTrue(PrivateFileWriter.linksOnTheWayAreTrusted(try link("slashed", "Documents/"), owner: getuid()))

        _ = try link("loopA", "loopB")
        XCTAssertFalse(PrivateFileWriter.linksOnTheWayAreTrusted(try link("loopB", "loopA"), owner: getuid()))
    }

    /// A read checks c11's own folders too: one another account owns is not
    /// read, though nothing is changed.
    func testAReadRefusesAStoreFolderAnotherAccountOwns() throws {
        let root = try looseFolder(sandbox.appendingPathComponent("store-\(UUID().uuidString)"))
        _ = try looseFolder(root.appendingPathComponent("sets"))
        XCTAssertTrue(PrivateFileWriter.storeFolderIsReadable(root.appendingPathComponent("sets"), storeRoot: root))
        XCTAssertFalse(PrivateFileWriter.storeFolderIsReadable(
            root.appendingPathComponent("sets"), storeRoot: root, expectedOwner: getuid() &+ 1))
        XCTAssertEqual(try permissions(root), 0o755, "a read changed a mode")
    }

    /// On a volume that keeps no owners, only a read in a store folder the
    /// walk judged takes a file as it is (C11-718). Any other read, such as a
    /// browser state load from a path the caller names, is refused there with
    /// its own error, even for a file that looks private: a disk set to ignore
    /// ownership shows every file as the reader's (C11-729). A link at a
    /// file's name and a file over the limit are refused either way.
    func testOnAVolumeThatKeepsNoOwnersOnlyAStoreFolderReadTakesAFileAsItIs() throws {
        let store = try looseFolder(sandbox.appendingPathComponent("ownerless"), mode: 0o700)
        let file = store.appendingPathComponent("marker")
        try PrivateFileWriter.write(Data("1000\n".utf8), to: file)
        XCTAssertEqual(chmod(file.path, mode_t(0o777)), 0)
        let kept = store.appendingPathComponent("kept")
        try PrivateFileWriter.write(Data("kept".utf8), to: kept)
        let link = store.appendingPathComponent("marker-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        PrivateFileWriter.foldersKeepingNoOwnersForTesting = [try Self.physical(store)]

        for name in [file, kept] {
            XCTAssertThrowsError(try PrivateFileWriter.readPrivateFile(at: name, maxBytes: 4096),
                                 "a read outside a store took \(name.lastPathComponent) from a disk that keeps no owners") {
                XCTAssertEqual($0 as? PrivateFileWriter.ReadError, .volumeKeepsNoOwners)
            }
        }
        XCTAssertThrowsError(try PrivateFileWriter.readPrivateFile(at: link, maxBytes: 4096)) {
            XCTAssertEqual($0 as? PrivateFileWriter.ReadError, .unsafeFile)
        }
        PrivateFileWriter.foldersKeepingNoOwnersForTesting = []
        XCTAssertEqual(try PrivateFileWriter.readPrivateFile(at: kept, maxBytes: 4096), Data("kept".utf8))
        PrivateFileWriter.foldersKeepingNoOwnersForTesting = [try Self.physical(store)]

        let folder = try XCTUnwrap(PrivateFileWriter.openStoreFolder(store, storeRoot: store, access: .read))
        XCTAssertTrue(folder.ignoresOwnership)
        XCTAssertEqual(try folder.read(named: "marker", maxBytes: 4096), Data("1000\n".utf8))
        XCTAssertThrowsError(try folder.read(named: "marker", maxBytes: 2))
        XCTAssertThrowsError(try folder.read(named: "marker-link", maxBytes: 4096))
    }

    /// A browser state save is refused, with the error a load would give,
    /// when its folder is on a volume that keeps no owners, before c11
    /// gathers any cookie or storage (C11-729). A folder that keeps owners,
    /// or one that is missing, is left to the write.
    @MainActor
    func testBrowserStateIsNotSavedToAVolumeThatKeepsNoOwners() throws {
        let ownerless = try looseFolder(sandbox.appendingPathComponent("usb"), mode: 0o700)
        let owned = try looseFolder(sandbox.appendingPathComponent("home"), mode: 0o700)
        PrivateFileWriter.foldersKeepingNoOwnersForTesting = [try Self.physical(ownerless)]

        XCTAssertThrowsError(try PrivateFileWriter.requireOwnersKept(in: ownerless)) {
            XCTAssertEqual($0 as? PrivateFileWriter.ReadError, .volumeKeepsNoOwners)
        }
        XCTAssertNoThrow(try PrivateFileWriter.requireOwnersKept(in: owned))
        XCTAssertNoThrow(try PrivateFileWriter.requireOwnersKept(in: sandbox.appendingPathComponent("missing")))

        let path = ownerless.appendingPathComponent("state.json").path
        switch TerminalController.shared.v2BrowserStateSave(params: ["path": path]) {
        case .ok:
            XCTFail("a state save to a disk that keeps no owners went ahead")
        case let .err(code, message, data):
            XCTAssertEqual(code, "unsafe_state_file")
            XCTAssertEqual(message, PrivateFileWriter.ReadError.volumeKeepsNoOwners.localizedDescription)
            XCTAssertEqual((data as? [String: Any])?["path"] as? String, path)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ownerless.path), [])

        // The write itself judges the file it makes, for a folder changed
        // after the check by path; other writers keep writing there.
        let state = ownerless.appendingPathComponent("state.json")
        XCTAssertThrowsError(try PrivateFileWriter.write(Data("{}".utf8), to: state, refusingVolumeKeepingNoOwners: true)) {
            XCTAssertEqual($0 as? PrivateFileWriter.ReadError, .volumeKeepsNoOwners)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ownerless.path), [])
        try PrivateFileWriter.write(Data("{}".utf8), to: state)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: ownerless.path), ["state.json"])
    }

    /// A helper c11 writes and something later runs by its path (the Claude
    /// teams `tmux` helper) is used only from a folder whose path no other
    /// account can change (C11-716): every folder above it root's or the
    /// user's and closed to others unless sticky, the path leading to the
    /// folder checked even after it moved, and never on a volume that keeps
    /// no owners.
    func testAHelperFolderIsTrustedOnlyWhereNoOtherAccountCanChangeItsPath() throws {
        func helperFolder(_ name: String, parentMode: mode_t, keepsNoOwners: Bool = false) throws -> PrivateFileWriter.StoreFolder {
            let parent = try looseFolder(sandbox.appendingPathComponent(name), mode: parentMode)
            XCTAssertEqual(chmod(parent.path, parentMode), 0)
            if keepsNoOwners { PrivateFileWriter.foldersKeepingNoOwnersForTesting = [try Self.physical(parent)] }
            let store = parent.appendingPathComponent("store", isDirectory: true)
            return try PrivateFileWriter.storeFolderForWriting(store.appendingPathComponent("bin"), storeRoot: store)
        }
        let own = try helperFolder("own", parentMode: 0o755)
        let ownPath = try Self.physical(sandbox.appendingPathComponent("own/store/bin"))
        XCTAssertEqual(own.pathNoOtherAccountCanChange(), ownPath)
        XCTAssertNil(try helperFolder("open", parentMode: 0o777).pathNoOtherAccountCanChange(),
                     "another account could rename a folder on the way")
        XCTAssertEqual(try helperFolder("sticky", parentMode: 0o1777).pathNoOtherAccountCanChange(),
                       try Self.physical(sandbox.appendingPathComponent("sticky/store/bin")),
                       "a sticky folder lets no other account rename what is in it")

        // Moved after its check, with another folder put in its place: the
        // path given is where the folder checked now is.
        let moved = ownPath + "-checked"
        XCTAssertEqual(rename(ownPath, moved), 0)
        XCTAssertEqual(mkdir(ownPath, 0o700), 0)
        XCTAssertEqual(own.pathNoOtherAccountCanChange(), moved)

        XCTAssertNil(try helperFolder("no-owners", parentMode: 0o755, keepsNoOwners: true).pathNoOtherAccountCanChange(),
                     "a helper ran from a volume that keeps no owners")

        // A disk that keeps owners mounted inside a folder on one that keeps
        // none: the folder above can be changed by any account.
        let above = try Self.physical(sandbox.appendingPathComponent("own"))
        XCTAssertNil(own.pathNoOtherAccountCanChange(volumeIgnoresOwnership: { PrivateFileWriter.currentPath(of: $0) == above }),
                     "a folder on the way keeps no owners")
        XCTAssertEqual(own.pathNoOtherAccountCanChange(volumeIgnoresOwnership: { _ in false }), moved)
    }

    /// An executable c11 writes for itself (the Claude teams `tmux` helper).
    func testWriteWithAModeGivesTheFileExactlyThatMode() throws {
        let destination = sandbox.appendingPathComponent("tool")
        try PrivateFileWriter.write(Data("#!/bin/sh\n".utf8), to: destination, mode: 0o700)
        XCTAssertEqual(try permissions(destination), 0o700)
    }

    // MARK: - C11-711, C11-715: the migration's link is exactly its own

    /// The link the migration makes for the state root, judged as it stands
    /// and with one part changed at a time.
    func testTheAdoptionLinkIsExactlyTheMigrationsLink() throws {
        let (support, sibling) = try adoptedStateRootFixture(target: C11Identity.Legacy.stateDirectoryName)
        XCTAssertEqual(C11Identity.Legacy.adoptedStateRoot(appSupport: support)?.path, sibling.path, "the migration's own link")
    }

    func testAnAdoptionLinkWhoseSiblingAnotherAccountOwnsIsRefused() throws {
        let (support, sibling) = try adoptedStateRootFixture(target: C11Identity.Legacy.stateDirectoryName)
        // A test cannot make a folder another account owns, so lstat reports one.
        let inspect: (String) -> stat? = { path in
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            if path == sibling.path { info.st_uid = getuid() &+ 1 }
            return info
        }
        let link = support.appendingPathComponent(C11Identity.stateDirectoryName)
        XCTAssertNotNil(C11Identity.Legacy.adoptedFolder(behind: link, named: C11Identity.Legacy.stateDirectoryName))
        XCTAssertNil(C11Identity.Legacy.adoptedFolder(behind: link, named: C11Identity.Legacy.stateDirectoryName, inspect: inspect))
    }

    func testAnAdoptionLinkWhoseSiblingIsAFileIsRefused() throws {
        let support = sandbox.appendingPathComponent("Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data().write(to: support.appendingPathComponent(C11Identity.Legacy.stateDirectoryName))
        try FileManager.default.createSymbolicLink(atPath: support.appendingPathComponent(C11Identity.stateDirectoryName).path,
                                                   withDestinationPath: C11Identity.Legacy.stateDirectoryName)
        XCTAssertNil(C11Identity.Legacy.adoptedStateRoot(appSupport: support))
    }

    func testAnAdoptionLinkWithATrailingSlashIsRefused() throws {
        let (support, _) = try adoptedStateRootFixture(target: C11Identity.Legacy.stateDirectoryName + "/")
        XCTAssertNil(C11Identity.Legacy.adoptedStateRoot(appSupport: support))
    }

    func testAnAdoptionLinkThatClimbsBackIntoItsOwnFolderIsRefused() throws {
        let (support, _) = try adoptedStateRootFixture(target: "../Application Support/" + C11Identity.Legacy.stateDirectoryName)
        XCTAssertNil(C11Identity.Legacy.adoptedStateRoot(appSupport: support))
    }

    /// On a case-insensitive volume this link reaches the very same folder.
    func testAnAdoptionLinkInAnotherCaseIsRefused() throws {
        let (support, _) = try adoptedStateRootFixture(target: C11Identity.Legacy.stateDirectoryName.uppercased())
        XCTAssertNil(C11Identity.Legacy.adoptedStateRoot(appSupport: support))
    }

    /// `~/.c11 -> .c11h`: the second home store root the migration links is
    /// tightened at launch like the first.
    func testTightenExistingStoreRootsFollowsTheRuntimeFoldersAdoptionLink() throws {
        let home = try makeHome()
        let adopted = try looseFolder(home.appendingPathComponent(C11Identity.Legacy.runtimeDirectoryName))
        let link = home.appendingPathComponent(C11Identity.runtimeDirectoryName)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: C11Identity.Legacy.runtimeDirectoryName)

        let changed = PrivateFileWriter.tightenExistingStoreRoots(PrivateFileWriter.storeRoots(home: home))

        XCTAssertEqual(changed.map(\.lastPathComponent), [C11Identity.runtimeDirectoryName])
        XCTAssertEqual(try permissions(adopted), 0o700)
        XCTAssertEqual(try fileType(link), mode_t(S_IFLNK))
    }

    func testEnsurePrivateDirectoryRefusesFolderAnotherUserOwns() throws {
        let folder = sandbox.appendingPathComponent("theirs", isDirectory: true)
        XCTAssertEqual(mkdir(folder.path, mode_t(0o777)), 0)
        XCTAssertEqual(chmod(folder.path, mode_t(0o777)), 0)

        // Another account's folder, as seen from this uid: the owner differs.
        XCTAssertThrowsError(try PrivateFileWriter.ensurePrivateDirectory(at: folder, expectedOwner: getuid() &+ 1))
        XCTAssertEqual(try permissions(folder), 0o777)
    }

    func testWritePrivateStoreTightensFolderAndWrites0600() throws {
        let previousUmask = umask(mode_t(0o022))
        defer { _ = umask(previousUmask) }
        let folder = sandbox.appendingPathComponent(".cmuxterm", isDirectory: true)
        XCTAssertEqual(mkdir(folder.path, mode_t(0o755)), 0)
        let store = folder.appendingPathComponent("tmux-compat-store.json")
        try Data("old".utf8).write(to: store)
        XCTAssertEqual(chmod(store.path, mode_t(0o644)), 0)

        try PrivateFileWriter.writePrivateStore(Data("captured pane text".utf8), to: store)

        XCTAssertEqual(try permissions(folder), 0o700)
        XCTAssertEqual(try permissions(store), 0o600)
        XCTAssertEqual(try Data(contentsOf: store), Data("captured pane text".utf8))
    }

    func testWritePrivateStoreOverrideFolderKeepsItsModeButFileIs0600() throws {
        let previousUmask = umask(mode_t(0o022))
        defer { _ = umask(previousUmask) }
        let folder = sandbox.appendingPathComponent("override", isDirectory: true)
        XCTAssertEqual(mkdir(folder.path, mode_t(0o755)), 0)
        let store = folder.appendingPathComponent("claude-hook-sessions.json")

        try PrivateFileWriter.writePrivateStore(Data("{}".utf8), to: store, tightenFolder: false)

        XCTAssertEqual(try permissions(folder), 0o755)
        XCTAssertEqual(try permissions(store), 0o600)
    }

    func testWriteCopyRefusesNonEmptyFolderAndDeletesNothing() throws {
        let out = sandbox.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out.appendingPathComponent("nested"), withIntermediateDirectories: true)
        let keep = out.appendingPathComponent("nested/keep.txt")
        try Data("operator file".utf8).write(to: keep)

        XCTAssertThrowsError(try PrivateFileWriter.writeCopy(Data("snapshot".utf8), to: out)) { error in
            XCTAssertEqual(error as? PrivateFileWriter.CopyError, .destinationIsNonEmptyDirectory(out.path))
        }
        XCTAssertEqual(try Data(contentsOf: keep), Data("operator file".utf8))
        XCTAssertEqual(try fileType(out), mode_t(S_IFDIR))
    }

    func testWriteCopyReplacesEmptyFolderWith0600File() throws {
        let previousUmask = umask(mode_t(0o022))
        defer { _ = umask(previousUmask) }
        let out = sandbox.appendingPathComponent("empty", isDirectory: true)
        XCTAssertEqual(mkdir(out.path, mode_t(0o755)), 0)

        try PrivateFileWriter.writeCopy(Data("snapshot".utf8), to: out)

        XCTAssertEqual(try fileType(out), mode_t(S_IFREG))
        XCTAssertEqual(try permissions(out), 0o600)
    }

    func testWriteCopyCreatesMissingParents0700AndKeepsExistingParentMode() throws {
        let previousUmask = umask(mode_t(0o022))
        defer { _ = umask(previousUmask) }
        let existing = sandbox.appendingPathComponent("Desktop", isDirectory: true)
        XCTAssertEqual(mkdir(existing.path, mode_t(0o755)), 0)
        XCTAssertEqual(chmod(existing.path, mode_t(0o755)), 0)
        let out = existing.appendingPathComponent("new/session.json")

        try PrivateFileWriter.writeCopy(Data("snapshot".utf8), to: out)

        XCTAssertEqual(try permissions(existing), 0o755)
        XCTAssertEqual(try permissions(existing.appendingPathComponent("new", isDirectory: true)), 0o700)
        XCTAssertEqual(try permissions(out), 0o600)
    }

    func testWriteCopyReplacesSymlinkWithoutWritingThroughIt() throws {
        let target = sandbox.appendingPathComponent("victim.txt")
        try Data("victim".utf8).write(to: target)
        let out = sandbox.appendingPathComponent("session.json")
        try FileManager.default.createSymbolicLink(at: out, withDestinationURL: target)

        try PrivateFileWriter.writeCopy(Data("snapshot".utf8), to: out)

        XCTAssertEqual(try fileType(out), mode_t(S_IFREG))
        XCTAssertEqual(try Data(contentsOf: target), Data("victim".utf8))
    }

    // The CLI prints `Error: \(error)`; the refusal must read as its sentence.
    func testDirectoryErrorPrintsItsLocalizedText() throws {
        let notAFolder = sandbox.appendingPathComponent(".cmuxterm")
        try Data("a file".utf8).write(to: notAFolder)

        XCTAssertThrowsError(try PrivateFileWriter.writePrivateStore(
            Data("{}".utf8), to: notAFolder.appendingPathComponent("tmux-compat-store.json"))) { error in
            XCTAssertTrue(error is PrivateFileWriter.DirectoryError, "\(type(of: error))")
            XCTAssertEqual(String(describing: error), error.localizedDescription)
            XCTAssertTrue("\(error)".contains(notAFolder.path), "\(error)")
        }
    }

    func testCopyErrorPrintsItsLocalizedText() throws {
        let out = sandbox.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: out.appendingPathComponent("keep.txt"))

        XCTAssertThrowsError(try PrivateFileWriter.writeCopy(Data("snapshot".utf8), to: out)) { error in
            XCTAssertTrue(error is PrivateFileWriter.CopyError, "\(type(of: error))")
            XCTAssertEqual(String(describing: error), error.localizedDescription)
            XCTAssertTrue("\(error)".contains(out.path), "\(error)")
        }
    }

    func testTightenExistingStoreRootsSetsRootsTo0700AndCreatesNothing() throws {
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        XCTAssertEqual(mkdir(home.path, mode_t(0o755)), 0)
        // mkdir honours the process umask, which this test does not own.
        XCTAssertEqual(chmod(home.path, mode_t(0o755)), 0)
        let roots = PrivateFileWriter.storeRoots(home: home)
        let snapshots = home.appendingPathComponent(".c11-snapshots", isDirectory: true)
        let cmuxterm = home.appendingPathComponent(".cmuxterm", isDirectory: true)
        let hookState = home.appendingPathComponent(".c11", isDirectory: true)
        XCTAssertEqual(roots.map(\.lastPathComponent), [".c11-snapshots", ".cmuxterm", ".c11"])
        // A 1.x store: a 0755 folder holding a 0644 file.
        XCTAssertEqual(mkdir(snapshots.path, mode_t(0o755)), 0)
        XCTAssertEqual(chmod(snapshots.path, mode_t(0o755)), 0)
        let old = snapshots.appendingPathComponent("01OLD.json")
        try Data("{}".utf8).write(to: old)
        XCTAssertEqual(chmod(old.path, mode_t(0o644)), 0)
        // A store that is the user's link to a 0755 folder is not followed.
        let adopted = home.appendingPathComponent("adopted", isDirectory: true)
        XCTAssertEqual(mkdir(adopted.path, mode_t(0o755)), 0)
        XCTAssertEqual(chmod(adopted.path, mode_t(0o755)), 0)
        try FileManager.default.createSymbolicLink(at: hookState, withDestinationURL: adopted)

        let changed = PrivateFileWriter.tightenExistingStoreRoots(roots)

        XCTAssertEqual(changed.map(\.lastPathComponent), [".c11-snapshots"])
        XCTAssertEqual(try permissions(snapshots), 0o700)
        XCTAssertEqual(try permissions(old), 0o644, "files inside are left alone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cmuxterm.path), "a missing root stays missing")
        XCTAssertEqual(try fileType(hookState), mode_t(S_IFLNK))
        XCTAssertEqual(try permissions(adopted), 0o755)
        XCTAssertEqual(try permissions(home), 0o755)
    }

    /// C11-711: on a Mac that adopted the earlier line's state, a store root is
    /// the migration's link to the folder it adopted. That link's folder is
    /// tightened at launch; no other link is followed.
    func testTightenExistingStoreRootsFollowsTheAdoptionLinkAndNoOtherLink() throws {
        let home = sandbox.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        func loose(_ name: String) throws -> URL {
            let url = home.appendingPathComponent(name, isDirectory: true)
            XCTAssertEqual(mkdir(url.path, mode_t(0o755)), 0)
            // mkdir honours the process umask, which this test does not own.
            XCTAssertEqual(chmod(url.path, mode_t(0o755)), 0)
            return url
        }
        func link(_ root: URL, to target: String) throws {
            try FileManager.default.createSymbolicLink(atPath: root.path, withDestinationPath: target)
        }
        let roots = PrivateFileWriter.storeRoots(home: home)
        XCTAssertEqual(roots.map(\.lastPathComponent), [".c11-snapshots", ".cmuxterm", ".c11"])
        // The migration's own link: the bare name of the sibling it adopted.
        let adopted = try loose(C11Identity.Legacy.snapshotDirectoryName)
        try link(roots[0], to: C11Identity.Legacy.snapshotDirectoryName)
        // A store the migration never links, linked by this user to a folder.
        let plain = try loose("plain")
        try link(roots[1], to: "plain")
        // The migration's name for the sibling, but the sibling is itself a link.
        let far = try loose("far")
        try link(home.appendingPathComponent(C11Identity.Legacy.runtimeDirectoryName), to: "far")
        try link(roots[2], to: C11Identity.Legacy.runtimeDirectoryName)

        // Judged for another account, the adoption link is not this user's.
        XCTAssertEqual(PrivateFileWriter.tightenExistingStoreRoots(roots, expectedOwner: getuid() + 1), [])
        XCTAssertEqual(try permissions(adopted), 0o755)

        let changed = PrivateFileWriter.tightenExistingStoreRoots(roots)

        XCTAssertEqual(changed.map(\.lastPathComponent), [".c11-snapshots"])
        XCTAssertEqual(try permissions(adopted), 0o700)
        XCTAssertEqual(try fileType(roots[0]), mode_t(S_IFLNK), "the link stays a link")
        XCTAssertEqual(try permissions(plain), 0o755, "a link the migration does not make was followed")
        XCTAssertEqual(try permissions(far), 0o755, "a chain of links was followed")
        XCTAssertEqual(PrivateFileWriter.tightenExistingStoreRoots(roots), [], "a second launch changes nothing")

        // The right root linked to another folder, with the folder the
        // migration would have named sitting right beside it.
        let other = sandbox.appendingPathComponent("other-home", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let otherRoots = PrivateFileWriter.storeRoots(home: other)
        for name in [C11Identity.Legacy.snapshotDirectoryName, "elsewhere"] {
            let url = other.appendingPathComponent(name, isDirectory: true)
            XCTAssertEqual(mkdir(url.path, mode_t(0o755)), 0)
            XCTAssertEqual(chmod(url.path, mode_t(0o755)), 0)
        }
        try link(otherRoots[0], to: "elsewhere")
        XCTAssertEqual(PrivateFileWriter.tightenExistingStoreRoots(otherRoots), [])
        XCTAssertEqual(try permissions(other.appendingPathComponent("elsewhere")), 0o755)
        XCTAssertEqual(try permissions(other.appendingPathComponent(C11Identity.Legacy.snapshotDirectoryName)), 0o755)
    }

    /// A home folder of its own for each call.
    private func makeHome() throws -> URL {
        let home = sandbox.appendingPathComponent("home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    /// A folder with exactly `mode`, whatever the process umask.
    private func looseFolder(_ url: URL, mode: mode_t = 0o755) throws -> URL {
        XCTAssertEqual(mkdir(url.path, mode), 0)
        XCTAssertEqual(chmod(url.path, mode), 0)
        return url
    }

    /// `<Application Support>/c11` linked to `target`, beside a real earlier
    /// state folder. Returns the support folder and that earlier folder.
    private func adoptedStateRootFixture(target: String) throws -> (URL, URL) {
        let support = sandbox.appendingPathComponent("support-\(UUID().uuidString)/Application Support", isDirectory: true)
        let sibling = support.appendingPathComponent(C11Identity.Legacy.stateDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: support.appendingPathComponent(C11Identity.stateDirectoryName).path,
                                                   withDestinationPath: target)
        return (support, sibling)
    }

    /// Links a fresh home's `~/.c11` and `~/.c11-snapshots` to `target` and
    /// checks that neither store writes there, and that each says why.
    private func assertStoreRootRefused(linkedTo target: URL, _ label: String,
                                        file: StaticString = #filePath, line: UInt = #line) throws {
        let home = try makeHome()
        let runtime = home.appendingPathComponent(C11Identity.runtimeDirectoryName, isDirectory: true)
        let snapshots = C11Identity.snapshotDirectory(home: home)
        for root in [runtime, snapshots] {
            try FileManager.default.createSymbolicLink(atPath: root.path, withDestinationPath: target.path)
        }
        let store = C11Identity.claudeHookStateFile(home: home)
        XCTAssertThrowsError(try PrivateFileWriter.writePrivateStore(Data("{}".utf8), to: store), label, file: file, line: line) {
            XCTAssertEqual($0 as? PrivateFileWriter.DirectoryError, .unsafeLinkedFolder(runtime.path), label, file: file, line: line)
        }
        XCTAssertThrowsError(try PrivateFileWriter.ensurePrivateStoreDirectory(
            at: snapshots.appendingPathComponent("sets"), storeRoot: snapshots), label, file: file, line: line) {
            XCTAssertEqual($0 as? PrivateFileWriter.DirectoryError, .unsafeLinkedFolder(snapshots.path), label, file: file, line: line)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent(store.lastPathComponent).path),
                       label, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("sets").path), label, file: file, line: line)
    }

    private func makeACL(_ text: String, on url: URL) throws -> acl_t {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = ["+a", text, url.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw POSIXError(.EIO) }
        guard let acl = acl_get_file(url.path, ACL_TYPE_EXTENDED) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return acl
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }

    private func fileType(_ url: URL) throws -> mode_t {
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        return info.st_mode & mode_t(S_IFMT)
    }

    // MARK: - C11-716: store I/O through the folder the walk checked

    /// Another account that can write a folder on the way puts its own folder
    /// where the store folder was, right after the check. The write, the read
    /// and the listing all stay in the folder that was checked.
    func testAFolderSwappedInAfterTheCheckIsNeverWrittenReadOrListed() throws {
        let home = try realHome()
        let root = home.appendingPathComponent(".c11", isDirectory: true)
        let moved = home.appendingPathComponent("moved", isDirectory: true)
        let decoy = try looseFolder(home.appendingPathComponent("decoy", isDirectory: true), mode: 0o700)
        try Data("planted".utf8).write(to: decoy.appendingPathComponent("planted.json"))
        StoreSwap.arm(root, decoy: decoy, movedTo: moved)

        let folder = try PrivateFileWriter.storeFolderForWriting(root, storeRoot: root)
        try folder.write(Data("state".utf8), named: "state.json")

        XCTAssertTrue(StoreSwap.happened(root), "the swap never ran")
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent("state.json")), Data("state".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["planted.json"],
                       "the write landed in the folder put there after the check")
        XCTAssertEqual(try folder.names(), ["state.json"])
        XCTAssertEqual(try folder.read(named: "state.json", maxBytes: 64), Data("state".utf8))
        XCTAssertThrowsError(try folder.read(named: "planted.json", maxBytes: 64))
        XCTAssertFalse(folder.contains("planted.json"))
        XCTAssertTrue(folder.remove(named: "state.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.appendingPathComponent("state.json").path))
    }

    /// A linked `~/Library`, or a relocated `~/Library/Application Support`,
    /// is judged like a linked store folder: written through, never chmodded,
    /// and refused when it leads to a folder others can write to. Without the
    /// link, c11's folder there is set to 0700 as before.
    func testAStoreUnderALinkedLibraryIsWrittenThroughAndNeverChmodded() throws {
        for linked in ["Library", "Library/Application Support"] {
            let home = try realHome()
            let relocated = try looseFolder(home.appendingPathComponent("Relocated", isDirectory: true))
            var inside = relocated
            if linked == "Library/Application Support" {
                _ = try looseFolder(home.appendingPathComponent("Library", isDirectory: true), mode: 0o700)
            } else {
                inside = try looseFolder(relocated.appendingPathComponent("Application Support", isDirectory: true))
            }
            let state = try looseFolder(inside.appendingPathComponent("c11", isDirectory: true))
            try FileManager.default.createSymbolicLink(atPath: home.appendingPathComponent(linked).path,
                                                       withDestinationPath: relocated.path)
            let root = home.appendingPathComponent("Library/Application Support/c11", isDirectory: true)
            for start: URL? in [home, nil] {
                let folder = try PrivateFileWriter.storeFolderForWriting(
                    root.appendingPathComponent("runtime", isDirectory: true), storeRoot: root, walkFrom: start)
                try folder.write(Data("marker".utf8), named: "marker")
                XCTAssertFalse(folder.isC11s, linked)
            }
            XCTAssertEqual(try permissions(state), 0o755, "c11 changed a folder it reached through \(linked)")
            XCTAssertEqual(try permissions(relocated), 0o755, linked)
            XCTAssertEqual(try permissions(state.appendingPathComponent("runtime")), 0o700, linked)
            XCTAssertEqual(try Data(contentsOf: state.appendingPathComponent("runtime/marker")), Data("marker".utf8))
        }

        // The same folders, not linked: c11's folder is set to 0700.
        let home = try realHome()
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let state = try looseFolder(support.appendingPathComponent("c11", isDirectory: true))
        try PrivateFileWriter.storeFolderForWriting(state.appendingPathComponent("runtime"), storeRoot: state, walkFrom: home)
            .write(Data("marker".utf8), named: "marker")
        XCTAssertEqual(try permissions(state), 0o700)

        // A linked Library that leads to a folder others can write to.
        let open = try realHome()
        let shared = try looseFolder(open.appendingPathComponent("shared", isDirectory: true), mode: 0o777)
        let openState = try looseFolder(shared.appendingPathComponent("Application Support", isDirectory: true), mode: 0o700)
        try FileManager.default.createSymbolicLink(atPath: open.appendingPathComponent("Library").path,
                                                   withDestinationPath: shared.path)
        let openRoot = open.appendingPathComponent("Library/Application Support/c11", isDirectory: true)
        XCTAssertThrowsError(try PrivateFileWriter.storeFolderForWriting(openRoot, storeRoot: openRoot, walkFrom: open))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: openState.path), [])
        XCTAssertEqual(try permissions(shared), 0o777)
    }

    /// Outside the home folder the walk starts at the top of the disk, so a
    /// link above the store root that another account owns is refused, and
    /// root's own links (the system's layout, like `/var`) are followed as a
    /// path is, judging nothing past them differently.
    func testLinksAboveAStoreRootOutsideHomeAreJudgedFromTheTop() throws {
        let base = try realHome()
        let real = try looseFolder(base.appendingPathComponent("real", isDirectory: true))
        let store = try looseFolder(real.appendingPathComponent("store", isDirectory: true))
        let link = base.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "real")
        let root = link.appendingPathComponent("store", isDirectory: true)
        func owned(by uid: uid_t) -> (String) -> stat? {
            { path in
                guard path == link.path else { return nil }
                var info = stat()
                guard lstat(path, &info) == 0 else { return nil }
                info.st_uid = uid
                return info
            }
        }

        XCTAssertThrowsError(try PrivateFileWriter.openStoreFolder(
            root, storeRoot: root, access: .write, inspect: owned(by: getuid() + 1)))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.path), [])
        XCTAssertEqual(try permissions(store), 0o755)

        let system = try XCTUnwrap(PrivateFileWriter.openStoreFolder(
            root, storeRoot: root, access: .write, inspect: owned(by: 0)))
        try system.write(Data("x".utf8), named: "x")
        XCTAssertTrue(system.isC11s)
        XCTAssertEqual(try permissions(store), 0o700, "past a link of root's the store is still c11's")

        // The temporary folder by its `/var` name: root's link, followed.
        let viaVar = URL(fileURLWithPath: "/var" + String(base.path.dropFirst("/private/var".count)), isDirectory: true)
            .appendingPathComponent("plain", isDirectory: true)
        XCTAssertTrue(base.path.hasPrefix("/private/var/"), base.path)
        try PrivateFileWriter.storeFolderForWriting(viaVar, storeRoot: viaVar).write(Data("y".utf8), named: "y")
        XCTAssertEqual(try permissions(base.appendingPathComponent("plain")), 0o700)
    }

    /// Inside the home folder too, a link of root's above a store root (one
    /// an administrator or a management profile made) is the system's
    /// layout: followed, and the store beyond it is still c11's.
    func testARootLinkAboveAStoreRootInsideHomeIsFollowed() throws {
        let home = try realHome()
        let managed = try looseFolder(home.appendingPathComponent("ManagedLibrary", isDirectory: true))
        let store = try looseFolder(managed.appendingPathComponent("store", isDirectory: true))
        let link = home.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "ManagedLibrary")
        let root = link.appendingPathComponent("store", isDirectory: true)
        let byRoot: (String) -> stat? = { path in
            guard path == link.path else { return nil }
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            info.st_uid = 0
            return info
        }
        let folder = try XCTUnwrap(PrivateFileWriter.openStoreFolder(
            root, storeRoot: root, access: .write, walkFrom: home, inspect: byRoot))
        XCTAssertTrue(folder.isC11s)
        XCTAssertEqual(try permissions(store), 0o700, "past a link of root's the store is still c11's")

        // A link of root's that leads on through a link of the user's is the
        // user's choice: written through, nothing changed.
        let real = try looseFolder(home.appendingPathComponent("RealLibrary", isDirectory: true))
        let usersStore = try looseFolder(real.appendingPathComponent("store", isDirectory: true))
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(atPath: home.appendingPathComponent("UsersLibrary").path,
                                                   withDestinationPath: "RealLibrary")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "UsersLibrary")
        let through = try XCTUnwrap(PrivateFileWriter.openStoreFolder(
            root, storeRoot: root, access: .write, walkFrom: home, inspect: byRoot))
        XCTAssertFalse(through.isC11s)
        try through.write(Data("x".utf8), named: "x")
        XCTAssertEqual(try permissions(usersStore), 0o755, "c11 changed a folder the user's link leads to")
    }

    /// A link that sits on a volume that keeps no owners could have been
    /// made by anyone there: it may lead only to a folder on such a volume.
    func testALinkOnAVolumeThatKeepsNoOwnersMayLeadOnlyToSuchAVolume() throws {
        let home = try realHome()
        let disk = try looseFolder(home.appendingPathComponent("disk", isDirectory: true), mode: 0o777)
        let onDisk = try looseFolder(disk.appendingPathComponent("c11", isDirectory: true), mode: 0o777)
        let privateFolder = try looseFolder(home.appendingPathComponent("Private", isDirectory: true), mode: 0o700)
        let ownerless = Self.volumesKeepingNoOwners([disk, onDisk])
        let root = home.appendingPathComponent(".c11", isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: root.path, withDestinationPath: "disk/steer")

        // `disk/steer`, rewritten by another account, steers to a private folder.
        try FileManager.default.createSymbolicLink(atPath: disk.appendingPathComponent("steer").path,
                                                   withDestinationPath: privateFolder.path)
        XCTAssertThrowsError(try PrivateFileWriter.openStoreFolder(
            root, storeRoot: root, access: .write, volumeIgnoresOwnership: ownerless))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: privateFolder.path), [])
        // Nor is anything made on the way before the refusal.
        XCTAssertThrowsError(try PrivateFileWriter.openStoreFolder(
            root.appendingPathComponent("runtime", isDirectory: true), storeRoot: root, access: .write,
            volumeIgnoresOwnership: ownerless))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: privateFolder.path), [],
                       "a folder was made past a link any account could have written")

        // The same link leading to a folder on that disk is the user's choice.
        try FileManager.default.removeItem(at: disk.appendingPathComponent("steer"))
        try FileManager.default.createSymbolicLink(atPath: disk.appendingPathComponent("steer").path,
                                                   withDestinationPath: "c11")
        let folder = try XCTUnwrap(PrivateFileWriter.openStoreFolder(
            root, storeRoot: root, access: .write, volumeIgnoresOwnership: ownerless))
        try folder.write(Data("ok".utf8), named: "state.json")
        XCTAssertEqual(try Data(contentsOf: onDisk.appendingPathComponent("state.json")), Data("ok".utf8))
        XCTAssertEqual(try permissions(onDisk), 0o777, "a folder on such a volume is never changed")
    }

    /// Nothing at a store name makes the walk wait: a FIFO where a folder, a
    /// file or the lock goes is refused at once.
    func testAFIFOAtAStoreNameIsRefusedWithoutWaiting() throws {
        let home = try realHome()
        let root = home.appendingPathComponent(".c11", isDirectory: true)
        XCTAssertEqual(mkfifo(root.path, 0o600), 0)
        XCTAssertThrowsError(try finishesQuickly { try PrivateFileWriter.storeFolderForWriting(root, storeRoot: root) })

        let other = try looseFolder(home.appendingPathComponent(".c11-snapshots", isDirectory: true), mode: 0o700)
        XCTAssertEqual(mkfifo(other.appendingPathComponent("x.json").path, 0o600), 0)
        let folder = try PrivateFileWriter.storeFolderForWriting(other, storeRoot: other)
        XCTAssertThrowsError(try finishesQuickly { try folder.read(named: "x.json", maxBytes: 64) })
        XCTAssertEqual(try finishesQuickly { folder.open(named: "x.json", flags: O_RDWR) }, -1)
    }

    /// A held folder lives for one operation: none of its descriptors outlive it.
    /// Only descriptors on this test's own home folder or under it count: other
    /// work in the process opens and closes its own at any moment (C11-759). Each
    /// walk starts at that home, so every descriptor the writer opens is counted.
    func testHeldFoldersLeaveNoDescriptorsOpen() throws {
        let home = try realHome()
        let root = home.appendingPathComponent(".c11", isDirectory: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("Linked", isDirectory: true),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root.path, withDestinationPath: "Linked")
        let own = try Self.physical(home)
        func openDescriptors() -> [String] {
            (0..<getdtablesize()).compactMap { descriptor in
                var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                guard fcntl(descriptor, F_GETPATH, &path) == 0 else { return nil }
                let name = String(cString: path)
                return name == own || name.hasPrefix(own + "/") ? name : nil
            }
        }
        func cycle() throws {
            let folder = try PrivateFileWriter.storeFolderForWriting(root.appendingPathComponent("runtime"), storeRoot: root,
                                                                      walkFrom: home)
            try folder.write(Data("x".utf8), named: "x")
            _ = try folder.read(named: "x", maxBytes: 8)
            _ = try folder.names()
            let lock = folder.open(named: "x.lock", flags: O_CREAT | O_RDWR)
            XCTAssertGreaterThanOrEqual(lock, 0)
            Darwin.close(lock)
            _ = try PrivateFileWriter.openStoreFolder(root, storeRoot: root, access: .read, walkFrom: home)
        }
        // The probe sees a descriptor held under this folder, so an empty answer below means none is left.
        let held = Darwin.open(home.appendingPathComponent("Linked").path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(held, 0)
        XCTAssertEqual(openDescriptors().count, 1)
        Darwin.close(held)
        for _ in 0..<200 { try cycle() }
        XCTAssertEqual(openDescriptors(), [])
    }

    /// Only `<Application Support>/c11` is the migration's `c11` link; a
    /// folder of that name anywhere else, linked to a `c11h` beside it, is the
    /// user's link and its folder keeps its mode.
    func testOnlyTheApplicationSupportC11LinkIsTheMigrations() throws {
        let home = try realHome()
        let projects = try looseFolder(home.appendingPathComponent("Projects", isDirectory: true))
        let sibling = try looseFolder(projects.appendingPathComponent(C11Identity.Legacy.stateDirectoryName, isDirectory: true))
        let root = projects.appendingPathComponent(C11Identity.stateDirectoryName, isDirectory: true)
        try FileManager.default.createSymbolicLink(atPath: root.path, withDestinationPath: C11Identity.Legacy.stateDirectoryName)
        let folder = try PrivateFileWriter.storeFolderForWriting(root, storeRoot: root, walkFrom: home)
        XCTAssertFalse(folder.isC11s)
        XCTAssertEqual(try permissions(sibling), 0o755)

        let (support, earlier) = try adoptedStateRootFixture(target: C11Identity.Legacy.stateDirectoryName)
        XCTAssertEqual(chmod(earlier.path, 0o755), 0)
        let adopted = support.appendingPathComponent(C11Identity.stateDirectoryName, isDirectory: true)
        XCTAssertTrue(try PrivateFileWriter.storeFolderForWriting(adopted, storeRoot: adopted).isC11s)
        XCTAssertEqual(try permissions(earlier), 0o700)
    }

    /// A fresh home folder under the sandbox, named by its real path.
    /// `url` with every link resolved, `/private` kept, as a descriptor reports it.
    private static func physical(_ url: URL) throws -> String {
        guard let resolved = Darwin.realpath(url.path, nil) else { throw POSIXError(.ENOENT) }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func realHome() throws -> URL {
        let home = try makeHome()
        guard let resolved = realpath(home.path, nil) else { throw POSIXError(.ENOENT) }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    /// Runs `body` on another thread and fails if it takes over five seconds.
    private func finishesQuickly<T>(_ body: @escaping () throws -> T, file: StaticString = #filePath,
                                    line: UInt = #line) throws -> T {
        let done = DispatchSemaphore(value: 0)
        var result: Result<T, Error>!
        DispatchQueue.global().async {
            result = Result { try body() }
            done.signal()
        }
        guard done.wait(timeout: .now() + 5) == .success else {
            XCTFail("it waited", file: file, line: line)
            throw POSIXError(.ETIMEDOUT)
        }
        return try result.get()
    }

    /// Stands in for `volumeIgnoresOwnership`: true for these folders only.
    static func volumesKeepingNoOwners(_ folders: [URL]) -> (Int32) -> Bool {
        let ids = Set(folders.compactMap { url -> [UInt64]? in
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            return [UInt64(info.st_dev), UInt64(info.st_ino)]
        })
        return { descriptor in
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { return false }
            return ids.contains([UInt64(info.st_dev), UInt64(info.st_ino)])
        }
    }
}

/// What another account that can write a folder on a store's way could do
/// (C11-716): put its own folder where the store folder was, right after c11
/// checked it. Armed for one folder; the swap runs once, from
/// `PrivateFileWriter.folderCheckedForTesting`.
enum StoreSwap {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var done: Set<String> = []

    static func arm(_ folder: URL, decoy: URL, movedTo moved: URL,
                    file: StaticString = #filePath, line: UInt = #line) {
        let target = PrivateFileWriter.lexical(folder).path
        let physical = folder.path
        PrivateFileWriter.folderCheckedForTesting = { checked in
            guard PrivateFileWriter.lexical(checked).path == target else { return }
            PrivateFileWriter.folderCheckedForTesting = nil
            XCTAssertEqual(rename(physical, moved.path), 0, "move the checked folder away", file: file, line: line)
            XCTAssertEqual(rename(decoy.path, physical), 0, "put another folder in its place", file: file, line: line)
            lock.lock()
            done.insert(target)
            lock.unlock()
        }
    }

    static func happened(_ folder: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return done.contains(PrivateFileWriter.lexical(folder).path)
    }

    static func disarm() { PrivateFileWriter.folderCheckedForTesting = nil }
}
