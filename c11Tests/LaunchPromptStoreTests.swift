import Darwin
import Foundation
import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

final class LaunchPromptStoreTests: XCTestCase {
    private var sandbox: URL!

    override func setUpWithError() throws {
        sandbox = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("LaunchPromptStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let sandbox { try FileManager.default.removeItem(at: sandbox) }
    }

    private var root: URL { sandbox.appendingPathComponent("Application Support/launch-prompts", isDirectory: true) }

    /// The path with every link resolved: what a prompt is staged under.
    private func physical(_ url: URL) throws -> String {
        let resolved = try XCTUnwrap(realpath(url.path, nil))
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func testExactUTF8CopyIncludingWhitespaceAndShellCharacters() throws {
        let caller = sandbox.appendingPathComponent("caller original.txt")
        let body = " \n\t'quotes' `touch sentinel` $(echo injection) $HOME 🪨 café\n" + String(repeating: "長", count: 11_000) + "\n  "
        let bytes = Data(body.utf8)
        try bytes.write(to: caller)
        let store = LaunchPromptStore(rootDirectory: root)
        let prompt = try store.stage(prompt: String(contentsOf: caller, encoding: .utf8))
        XCTAssertNotEqual(prompt.url, caller)
        XCTAssertEqual(try Data(contentsOf: prompt.url), bytes)
        store.discard(prompt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prompt.url.path))
        XCTAssertEqual(try Data(contentsOf: caller), bytes)
    }

    func testPrivateDirectoryAndFileModes() throws {
        let store = LaunchPromptStore(rootDirectory: root)
        let prompt = try store.stage(prompt: "synthetic private fixture")
        XCTAssertEqual(try permissions(root), 0o700)
        XCTAssertEqual(try permissions(prompt.url.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try permissions(prompt.url), 0o600)
    }

    func testActiveFileSurvivesOldTimestampAndLateReadUntilClose() throws {
        let store = LaunchPromptStore(rootDirectory: root)
        let prompt = try store.stage(prompt: "delayed synthetic fixture\n")
        let owner = UUID()
        try store.retain(prompt, owner: owner)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: prompt.url.path)
        // Subsequent staging cannot sweep an old file retained by a live tab.
        _ = try store.stage(prompt: "new launch")
        store.discard(prompt)
        XCTAssertEqual(try String(contentsOf: prompt.url, encoding: .utf8), "delayed synthetic fixture\n")
        store.release(owner: owner)
        store.waitForPendingCleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: prompt.url.path))
    }

    func testCloseCleansAllFilesForOnlyThatActualOwner() throws {
        let store = LaunchPromptStore(rootDirectory: root)
        let first = try store.stage(prompt: "first")
        let second = try store.stage(prompt: "second")
        let other = try store.stage(prompt: "other")
        let closedOwner = UUID()
        let otherOwner = UUID()
        try store.retain(first, owner: closedOwner)
        try store.retain(second, owner: closedOwner)
        try store.retain(other, owner: otherOwner)
        store.release(owner: closedOwner)
        store.waitForPendingCleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.url.path))
        XCTAssertEqual(try Data(contentsOf: other.url), Data("other".utf8))
    }

    func testCloseBeforeBindRejectsLateLaunchAndFailureDiscardRemovesFile() throws {
        let store = LaunchPromptStore(rootDirectory: root)
        let prompt = try store.stage(prompt: "not yet committed")
        let owner = UUID()
        store.release(owner: owner)
        XCTAssertThrowsError(try store.retain(prompt, owner: owner)) { error in
            XCTAssertEqual(error as? LaunchPromptStore.StoreError, .ownerReleased)
        }
        store.discard(prompt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prompt.url.path))
    }

    func testAnotherStoreCannotBindOrDeleteOurPrompt() throws {
        let firstStore = LaunchPromptStore(rootDirectory: root)
        let secondStore = LaunchPromptStore(rootDirectory: root)
        let first = try firstStore.stage(prompt: "first instance")
        let second = try secondStore.stage(prompt: "second instance")
        XCTAssertNotEqual(first.url.deletingLastPathComponent(), second.url.deletingLastPathComponent())
        XCTAssertThrowsError(try secondStore.retain(first, owner: UUID()))
        secondStore.discard(first)
        let owner = UUID()
        try firstStore.retain(first, owner: owner)
        firstStore.release(owner: owner)
        firstStore.waitForPendingCleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertEqual(try Data(contentsOf: second.url), Data("second instance".utf8))
    }

    func testExclusiveCreationCannotOverwriteAnExistingPrompt() throws {
        let fixedID = UUID()
        let store = LaunchPromptStore(rootDirectory: root, nextFileID: { fixedID })
        let first = try store.stage(prompt: "original")
        XCTAssertThrowsError(try store.stage(prompt: "replacement"))
        XCTAssertEqual(try String(contentsOf: first.url, encoding: .utf8), "original")
    }

    func testSymlinkRootIsRefusedWithoutWritingTarget() throws {
        let target = sandbox.appendingPathComponent("external", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: target)
        let store = LaunchPromptStore(rootDirectory: root)
        XCTAssertThrowsError(try store.stage(prompt: "must not be written"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
    }

    /// C11-711: on a Mac that adopted the earlier line's state the state root
    /// is the migration's link. When no prompt was ever staged there, the walk
    /// that creates the missing folders reaches that link and must pass it.
    func testTheAdoptedStateRootLinkIsPassedWhenItsRuntimeFolderIsMissing() throws {
        let support = sandbox.appendingPathComponent("Application Support", isDirectory: true)
        let earlier = support.appendingPathComponent(C11Identity.Legacy.stateDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: support.appendingPathComponent(C11Identity.stateDirectoryName).path,
            withDestinationPath: C11Identity.Legacy.stateDirectoryName)
        let adoptedRoot = LaunchPromptStore.defaultRootDirectory(applicationSupport: support)
        let prompt = try LaunchPromptStore(rootDirectory: adoptedRoot).stage(prompt: "adopted fixture")
        XCTAssertEqual(try String(contentsOf: prompt.url, encoding: .utf8), "adopted fixture")
        // An agent reads its prompt by path, so the path given is the real
        // folder's, every link resolved (C11-716).
        XCTAssertTrue(prompt.url.path.hasPrefix(try physical(earlier.appendingPathComponent("runtime/launch-prompts")) + "/"), prompt.url.path)
        XCTAssertEqual(try permissions(earlier.appendingPathComponent("runtime/launch-prompts")), 0o700)
    }

    // MARK: - C11-715: a state root the user linked elsewhere

    /// The state root linked to a folder of the user's, with the earlier
    /// line's folder sitting right beside it: prompts are staged there, and
    /// the folder keeps the mode the user gave it.
    func testAStateRootTheUserLinkedIsWrittenThroughAndKeepsItsMode() throws {
        let (support, elsewhere) = try stateRootLinkedElsewhere(mode: 0o755)
        let prompt = try LaunchPromptStore(rootDirectory: LaunchPromptStore.defaultRootDirectory(applicationSupport: support))
            .stage(prompt: "through the user's link")
        XCTAssertEqual(try String(contentsOf: prompt.url, encoding: .utf8), "through the user's link")
        XCTAssertEqual(try permissions(elsewhere), 0o755, "c11 changed the mode of a folder the user linked")
        XCTAssertEqual(try permissions(elsewhere.appendingPathComponent("runtime/launch-prompts")), 0o700)
        XCTAssertEqual(try permissions(prompt.url), 0o600)
    }

    /// Linked to a folder anyone can write to, the state root is refused even
    /// when the folders under it already exist, so the walk stops nowhere short.
    func testAStateRootLinkedToAFolderOthersCanWriteIsRefusedWhenItsFoldersExist() throws {
        let (support, elsewhere) = try stateRootLinkedElsewhere(mode: 0o777)
        let prompts = elsewhere.appendingPathComponent("runtime/launch-prompts", isDirectory: true)
        try FileManager.default.createDirectory(at: prompts, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(prompts.path, mode_t(0o700)), 0)
        let store = LaunchPromptStore(rootDirectory: LaunchPromptStore.defaultRootDirectory(applicationSupport: support))
        XCTAssertThrowsError(try store.stage(prompt: "must not be written")) {
            XCTAssertEqual($0 as? LaunchPromptStore.StoreError, .unsafeDirectory)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prompts.path), [])
        XCTAssertEqual(try permissions(elsewhere), 0o777)
    }

    /// Under the user's link, a launch-prompts folder that is not already 0700
    /// is refused, not set to 0700.
    func testALaunchPromptsFolderUnderTheUsersLinkKeepsItsMode() throws {
        let (support, elsewhere) = try stateRootLinkedElsewhere(mode: 0o755)
        let prompts = elsewhere.appendingPathComponent("runtime/launch-prompts", isDirectory: true)
        try FileManager.default.createDirectory(at: prompts, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(prompts.path, mode_t(0o755)), 0)
        let store = LaunchPromptStore(rootDirectory: LaunchPromptStore.defaultRootDirectory(applicationSupport: support))
        XCTAssertThrowsError(try store.stage(prompt: "must not be written")) {
            XCTAssertEqual($0 as? LaunchPromptStore.StoreError, .unsafeDirectory)
        }
        XCTAssertEqual(try permissions(prompts), 0o755, "c11 changed the mode of a folder under the user's link")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prompts.path), [])
    }

    /// Under the user's link, a 0700 launch-prompts folder with an allow ACL
    /// a prompt would inherit is refused.
    func testALaunchPromptsFolderWithAnAllowACLUnderTheUsersLinkIsRefused() throws {
        let (support, elsewhere) = try stateRootLinkedElsewhere(mode: 0o755)
        let prompts = elsewhere.appendingPathComponent("runtime/launch-prompts", isDirectory: true)
        try FileManager.default.createDirectory(at: prompts, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(prompts.path, mode_t(0o700)), 0)
        try addACL("everyone allow add_file,add_subdirectory,file_inherit,directory_inherit", to: prompts)
        let store = LaunchPromptStore(rootDirectory: LaunchPromptStore.defaultRootDirectory(applicationSupport: support))
        XCTAssertThrowsError(try store.stage(prompt: "must not be written")) {
            XCTAssertEqual($0 as? LaunchPromptStore.StoreError, .unsafeDirectory)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prompts.path), [])
    }

    /// Under the user's link, a runtime folder others can write to is refused.
    func testARuntimeFolderOthersCanWriteUnderTheUsersLinkIsRefused() throws {
        let (support, elsewhere) = try stateRootLinkedElsewhere(mode: 0o755)
        let runtime = elsewhere.appendingPathComponent("runtime", isDirectory: true)
        XCTAssertEqual(mkdir(runtime.path, mode_t(0o777)), 0)
        XCTAssertEqual(chmod(runtime.path, mode_t(0o777)), 0)
        let store = LaunchPromptStore(rootDirectory: LaunchPromptStore.defaultRootDirectory(applicationSupport: support))
        XCTAssertThrowsError(try store.stage(prompt: "must not be written"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: runtime.path), [])
        XCTAssertEqual(try permissions(runtime), 0o777)
    }

    /// An agent takes its prompt as instructions and reads it by path, so on
    /// a volume that keeps no owners, where any account could change it, the
    /// prompt is staged in c11's own per-user folder instead, and the launch
    /// still works. With no such folder to use, nothing is staged (C11-716).
    func testOnAVolumeThatKeepsNoOwnersAPromptIsStagedInC11sOwnFolder() throws {
        let usb = sandbox.appendingPathComponent("usb", isDirectory: true)
        XCTAssertEqual(mkdir(usb.path, mode_t(0o755)), 0)
        let prompts = usb.appendingPathComponent("launch-prompts", isDirectory: true)
        let userTemp = sandbox.appendingPathComponent("user-temp", isDirectory: true)
        XCTAssertEqual(mkdir(userTemp.path, mode_t(0o700)), 0)
        let fallback = userTemp.appendingPathComponent("c11/launch-prompts", isDirectory: true)
        let resolved = try XCTUnwrap(realpath(usb.path, nil))
        let usbPath = String(cString: resolved)
        free(resolved)
        let onUSB: (Int32) -> Bool = { fd in
            guard let path = PrivateFileWriter.currentPath(of: fd) else { return false }
            return path == usbPath || path.hasPrefix(usbPath + "/")
        }
        let store = LaunchPromptStore(rootDirectory: prompts, ownerlessFallbackDirectory: fallback,
                                      volumeIgnoresOwnership: onUSB)
        let staged = try store.stage(prompt: "read me")
        XCTAssertEqual(staged.url.deletingLastPathComponent().deletingLastPathComponent().path, try physical(fallback))
        XCTAssertEqual(try String(contentsOf: staged.url, encoding: .utf8), "read me")
        XCTAssertEqual(try permissions(fallback), 0o700)
        XCTAssertEqual(try permissions(staged.url), 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prompts.path), [],
                       "a prompt was staged on a volume that keeps no owners")
        XCTAssertNoThrow(try store.validate(staged))
        store.discard(staged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.url.path))

        let nowhere = LaunchPromptStore(rootDirectory: prompts, ownerlessFallbackDirectory: nil, volumeIgnoresOwnership: onUSB)
        XCTAssertThrowsError(try nowhere.stage(prompt: "must not be written")) {
            XCTAssertEqual($0 as? LaunchPromptStore.StoreError, .unsafeDirectory)
        }
        let bothOwnerless = LaunchPromptStore(rootDirectory: prompts, ownerlessFallbackDirectory: fallback,
                                              volumeIgnoresOwnership: { _ in true })
        XCTAssertThrowsError(try bothOwnerless.stage(prompt: "must not be written"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: prompts.path), [])
    }

    /// The shim's rule: a prompt is staged only under a path no other account
    /// can change. Under a folder others can rename things in, c11's own
    /// per-user folder takes it; under a sticky one, it stays (C11-716).
    func testAPromptIsStagedOnlyUnderAPathNoOtherAccountCanChange() throws {
        let userTemp = sandbox.appendingPathComponent("user-temp", isDirectory: true)
        XCTAssertEqual(mkdir(userTemp.path, mode_t(0o700)), 0)
        let fallback = userTemp.appendingPathComponent("c11/launch-prompts", isDirectory: true)
        func prompts(under name: String, mode: mode_t) throws -> URL {
            let parent = sandbox.appendingPathComponent(name, isDirectory: true)
            XCTAssertEqual(mkdir(parent.path, mode), 0)
            XCTAssertEqual(chmod(parent.path, mode), 0)
            return parent.appendingPathComponent("launch-prompts", isDirectory: true)
        }
        let open = try prompts(under: "open", mode: 0o777)
        let moved = try LaunchPromptStore(rootDirectory: open, ownerlessFallbackDirectory: fallback).stage(prompt: "read me")
        XCTAssertEqual(moved.url.deletingLastPathComponent().deletingLastPathComponent().path, try physical(fallback))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: open.path), [],
                       "a prompt was staged where another account could rename its folder")

        let sticky = try prompts(under: "sticky", mode: 0o1777)
        let kept = try LaunchPromptStore(rootDirectory: sticky, ownerlessFallbackDirectory: fallback).stage(prompt: "read me")
        XCTAssertEqual(kept.url.deletingLastPathComponent().deletingLastPathComponent().path, try physical(sticky))
    }

    /// A prompt whose mode changed after it was staged is not released.
    func testAPromptWhoseModeChangedIsNotReleased() throws {
        let owned = LaunchPromptStore(rootDirectory: root)
        let here = try owned.stage(prompt: "on a disk that keeps owners")
        XCTAssertEqual(chmod(here.url.path, mode_t(0o700)), 0)
        XCTAssertThrowsError(try owned.validate(here))
        owned.discard(here)
        XCTAssertTrue(FileManager.default.fileExists(atPath: here.url.path))
    }

    /// The migration's own link keeps c11's right to set launch-prompts 0700.
    func testTheAdoptedStateRootLinkStillHasItsLaunchPromptsFolderTightened() throws {
        let support = sandbox.appendingPathComponent("Application Support", isDirectory: true)
        let earlier = support.appendingPathComponent(C11Identity.Legacy.stateDirectoryName, isDirectory: true)
        let prompts = earlier.appendingPathComponent("runtime/launch-prompts", isDirectory: true)
        try FileManager.default.createDirectory(at: prompts, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(prompts.path, mode_t(0o755)), 0)
        try FileManager.default.createSymbolicLink(
            atPath: support.appendingPathComponent(C11Identity.stateDirectoryName).path,
            withDestinationPath: C11Identity.Legacy.stateDirectoryName)
        let prompt = try LaunchPromptStore(rootDirectory: LaunchPromptStore.defaultRootDirectory(applicationSupport: support))
            .stage(prompt: "adopted fixture")
        XCTAssertEqual(try String(contentsOf: prompt.url, encoding: .utf8), "adopted fixture")
        XCTAssertEqual(try permissions(prompts), 0o700)
    }

    private func addACL(_ text: String, to url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = ["+a", text, url.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    /// `<support>/c11` linked to `<support>/elsewhere` (made with `mode`),
    /// beside the earlier line's real folder.
    private func stateRootLinkedElsewhere(mode: mode_t) throws -> (support: URL, elsewhere: URL) {
        let support = sandbox.appendingPathComponent("Application Support", isDirectory: true)
        let elsewhere = support.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(elsewhere.path, mode), 0)
        try FileManager.default.createDirectory(
            at: support.appendingPathComponent(C11Identity.Legacy.stateDirectoryName, isDirectory: true),
            withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: support.appendingPathComponent(C11Identity.stateDirectoryName).path, withDestinationPath: "elsewhere")
        return (support, elsewhere)
    }

    func testSymlinkFileIsRefusedWithoutReadingOrDeletingTarget() throws {
        let store = LaunchPromptStore(rootDirectory: root)
        let prompt = try store.stage(prompt: "staged")
        let target = sandbox.appendingPathComponent("caller-owned.txt")
        try Data("caller-owned bytes".utf8).write(to: target)
        try FileManager.default.removeItem(at: prompt.url)
        try FileManager.default.createSymbolicLink(at: prompt.url, withDestinationURL: target)
        XCTAssertThrowsError(try store.validate(prompt)) { error in
            XCTAssertEqual(error as? LaunchPromptStore.StoreError, .unsafeFile)
        }
        store.discard(prompt)
        XCTAssertEqual(try Data(contentsOf: target), Data("caller-owned bytes".utf8))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: prompt.url.path), target.path)
    }

    func testExclusiveCreationRefusesAnExistingSymlink() throws {
        let fixedID = UUID()
        let store = LaunchPromptStore(rootDirectory: root, nextFileID: { fixedID })
        let prompt = try store.stage(prompt: "original")
        let target = sandbox.appendingPathComponent("external-original.txt")
        try Data("unchanged target".utf8).write(to: target)
        try FileManager.default.removeItem(at: prompt.url)
        try FileManager.default.createSymbolicLink(at: prompt.url, withDestinationURL: target)
        XCTAssertThrowsError(try store.stage(prompt: "must never reach target"))
        XCTAssertEqual(try Data(contentsOf: target), Data("unchanged target".utf8))
    }

    func testNamespaceReplacementIsRefusedAndCleanupUsesOriginalDirectory() throws {
        let store = LaunchPromptStore(rootDirectory: root)
        let prompt = try store.stage(prompt: "original private copy")
        let directory = prompt.url.deletingLastPathComponent()
        let moved = sandbox.appendingPathComponent("original namespace", isDirectory: true)
        let replacement = sandbox.appendingPathComponent("replacement", isDirectory: true)
        try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
        let externalFile = replacement.appendingPathComponent(prompt.url.lastPathComponent)
        try Data("other instance data".utf8).write(to: externalFile)
        try FileManager.default.moveItem(at: directory, to: moved)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: replacement)
        XCTAssertThrowsError(try store.validate(prompt))
        XCTAssertThrowsError(try store.stage(prompt: "must not stage into substitute"))
        store.discard(prompt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: moved.appendingPathComponent(prompt.url.lastPathComponent).path))
        XCTAssertEqual(try Data(contentsOf: externalFile), Data("other instance data".utf8))
    }

    func testUnwritableRootFailsBeforeCreatingAFile() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(root.path, 0o500), 0)
        defer { chmod(root.path, 0o700) }
        let store = LaunchPromptStore(rootDirectory: root)
        XCTAssertThrowsError(try store.stage(prompt: "cannot stage"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testWhitespaceOnlyPromptDoesNotCreateRuntimeDirectory() {
        let store = LaunchPromptStore(rootDirectory: root)
        XCTAssertThrowsError(try store.stage(prompt: " \t\r\n"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testRepeatedRetainIsIdempotentButCannotTransferOwnership() throws {
        let store = LaunchPromptStore(rootDirectory: root)
        let prompt = try store.stage(prompt: "bound once")
        let owner = UUID()
        try store.retain(prompt, owner: owner)
        try store.retain(prompt, owner: owner)
        XCTAssertThrowsError(try store.retain(prompt, owner: UUID())) { error in
            XCTAssertEqual(error as? LaunchPromptStore.StoreError, .alreadyRetained)
        }
        store.release(owner: owner)
        store.waitForPendingCleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: prompt.url.path))
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }

    // MARK: - C11-716: a root swapped after its check

    /// The prompts root swapped for another folder right after the walk
    /// checked it: the prompt is refused or written in the folder checked,
    /// and the folder swapped in receives nothing.
    func testARootSwappedAfterItsCheckReceivesNothing() throws {
        addTeardownBlock { StoreSwap.disarm() }
        let decoy = sandbox.appendingPathComponent("decoy", isDirectory: true)
        try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
        let moved = sandbox.appendingPathComponent("moved", isDirectory: true)
        StoreSwap.arm(root, decoy: decoy, movedTo: moved)
        let staged = Result { try LaunchPromptStore(rootDirectory: root).stage(prompt: "after the swap") }
        XCTAssertTrue(StoreSwap.happened(root))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [],
                       "the folder put in place after the check received the prompt")
        if case .success(let prompt) = staged {
            XCTAssertFalse(prompt.url.path.hasPrefix(root.path + "/"), "a staged prompt is read by a path that now leads elsewhere")
        }
    }
}
