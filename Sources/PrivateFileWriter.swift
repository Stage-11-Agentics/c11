import Darwin
import Foundation

enum PrivateFileWriter {
    enum ReadError: LocalizedError, Equatable {
        case invalidSizeLimit
        case unsafeFile
        case tooLarge
        /// On a volume that keeps no owners (FAT, exFAT, or a disk set to
        /// ignore ownership), where any account could have written the file
        /// and nothing says otherwise (C11-729).
        case volumeKeepsNoOwners

        var errorDescription: String? {
            switch self {
            case .invalidSizeLimit:
                return String(localized: "browser.state.file.invalidSizeLimit", defaultValue: "State file size limit must be nonnegative")
            case .unsafeFile:
                return String(localized: "browser.state.file.unsafeWithACL", defaultValue: "State file must be a regular file (not a symlink) owned by the current user, not writable by group or others, and without allow ACLs")
            case .tooLarge:
                return String(localized: "browser.state.file.tooLarge", defaultValue: "State file exceeds the maximum allowed size")
            case .volumeKeepsNoOwners:
                return String(localized: "browser.state.file.volumeKeepsNoOwners", defaultValue: "State file is on a disk that keeps no owners (FAT, exFAT, or a disk set to ignore ownership), where any account could change it. c11 reads such a file only from a disk that keeps owners.")
            }
        }
    }

    /// `description` is the localized text, so a caller that prints the error
    /// (`"\(error)"`, the CLI's `Error: …`) shows the sentence, not the case.
    enum DirectoryError: LocalizedError, Equatable, CustomStringConvertible {
        /// The path is a symlink, not a folder, or a folder another uid owns.
        case unsafeDirectory(String)
        /// A link on the way to one of c11's stores that c11 may not follow,
        /// or a folder it reached through one that it may not use: another
        /// account's link or folder, or one other accounts can write to (C11-715).
        case unsafeLinkedFolder(String)

        var errorDescription: String? {
            switch self {
            case .unsafeDirectory(let path):
                return String(localized: "privateFile.directory.unsafe", defaultValue: "Refusing to use \(path): it must be a folder owned by the current user, not a symlink.")
            case .unsafeLinkedFolder(let path):
                return String(localized: "privateFile.directory.unsafeLink", defaultValue: "Refusing to use \(path): a folder c11 reaches through a link must belong to the current user and must not be writable by other users.")
            }
        }

        var description: String { errorDescription ?? "" }
    }

    /// What `writeCopy` found at its destination. Prints as its localized text.
    enum CopyError: LocalizedError, Equatable, CustomStringConvertible {
        /// The destination is a folder with something in it. Nothing was written or deleted.
        case destinationIsNonEmptyDirectory(String)

        var errorDescription: String? {
            switch self {
            case .destinationIsNonEmptyDirectory(let path):
                return String(localized: "privateFile.copy.nonEmptyDirectory", defaultValue: "\(path) is a folder that is not empty. Nothing was written there.")
            }
        }

        var description: String { errorDescription ?? "" }
    }

    /// The roots of c11's own private stores under `home` (C11H-364 L15, L17,
    /// L18): `~/.c11-snapshots`, `~/.cmuxterm` (the CLI's tmux-compat store)
    /// and `~/.c11` (Claude hook state). An operator's
    /// `CMUX_CLAUDE_HOOK_STATE_PATH` folder is theirs and is not one of them.
    static func storeRoots(home: URL) -> [URL] {
        [
            C11Identity.snapshotDirectory(home: home),
            home.appendingPathComponent(".cmuxterm", isDirectory: true),
            C11Identity.claudeHookStateFile(home: home).deletingLastPathComponent(),
        ]
    }

    /// Sets each existing store root to 0700, once at launch, so a store an
    /// earlier c11 left 0755 is closed before c11 next writes there. Modes
    /// only: a missing root stays missing, a folder another account owns is
    /// left as it is, and the files inside are untouched, since a 0700 folder
    /// already closes them. A root that is a symlink is followed in one case:
    /// the link first-launch migration makes to the folder it adopted
    /// (`C11Identity.Legacy.adoptedStoreRoot`), whose real folder is tightened.
    /// A link of the user's is never tightened. Each root goes through the
    /// store walk (`openStoreFolder`). Returns the roots it changed.
    @discardableResult
    static func tightenExistingStoreRoots(_ roots: [URL], expectedOwner: uid_t = getuid()) -> [URL] {
        roots.filter { root in
            (try? openStoreFolder(root, storeRoot: root, access: .tighten, expectedOwner: expectedOwner))?.changedMode == true
        }
    }

    /// Makes `url` a private folder: missing folders (parents included) are
    /// created 0700. An existing folder at `url` must be owned by
    /// `expectedOwner` and not be a symlink; `tightenExisting` sets it to 0700.
    /// Existing parents are left as they are.
    static func ensurePrivateDirectory(
        at url: URL,
        tightenExisting: Bool = true,
        expectedOwner: uid_t = getuid()
    ) throws {
        let path = url.standardizedFileURL.path
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { throw posixError() }
            let parent = url.standardizedFileURL.deletingLastPathComponent()
            if parent.path != path {
                try createMissingPrivateDirectories(at: parent)
            }
            if mkdir(path, mode_t(0o700)) != 0, errno != EEXIST { throw posixError() }
            // Created here (or raced by our own process): always exactly 0700.
            try verifyOwnedDirectory(path: path, expectedOwner: expectedOwner, chmodTo: 0o700)
            return
        }
        try verifyOwnedDirectory(path: path, expectedOwner: expectedOwner, chmodTo: tightenExisting ? 0o700 : nil)
    }

    // MARK: - Store folders (C11-715, C11-716)

    /// What a walk to a store folder may do on its way.
    enum StoreAccess {
        /// Makes missing folders 0700 and sets c11's own folders to 0700.
        case write
        /// Makes and changes nothing. Nil when a folder on the way is missing.
        case read
        /// Makes nothing, but sets c11's own folders that exist to 0700: the
        /// launch-time tighten, and a lookup that may add a lock file. Nil
        /// when a folder on the way is missing.
        case tighten
    }

    #if DEBUG
    // Check-only forms, for tests: every store uses the folder `openStoreFolder` returns, never a path again.
    /// Makes `folder`, which is `storeRoot` or a folder under it, ready for one
    /// of c11's own stores, by the walk `openStoreFolder` makes. Kept for a
    /// check alone: a store that writes, reads or lists uses the folder that
    /// walk returns, never the path again.
    static func ensurePrivateStoreDirectory(
        at folder: URL,
        storeRoot: URL,
        expectedOwner: uid_t = getuid(),
        volumeIgnoresOwnership: @escaping (Int32) -> Bool = PrivateFileWriter.volumeIgnoresOwnership
    ) throws {
        _ = try openStoreFolder(folder, storeRoot: storeRoot, access: .write, expectedOwner: expectedOwner,
                                volumeIgnoresOwnership: volumeIgnoresOwnership)
    }

    /// Whether `folder` (`storeRoot` or a folder under it) may be read, by the
    /// rule writes follow, without creating or changing anything (C11-715). A
    /// folder that does not exist yet is readable: there is nothing in it. A
    /// refused one is not.
    static func storeFolderIsReadable(
        _ folder: URL,
        storeRoot: URL,
        expectedOwner: uid_t = getuid(),
        volumeIgnoresOwnership: @escaping (Int32) -> Bool = PrivateFileWriter.volumeIgnoresOwnership
    ) -> Bool {
        do {
            _ = try openStoreFolder(folder, storeRoot: storeRoot, access: .read, expectedOwner: expectedOwner,
                                    volumeIgnoresOwnership: volumeIgnoresOwnership)
            return true
        } catch {
            return false
        }
    }
    #endif

    /// Opens `folder`, which is `storeRoot` or a folder under it, for one of
    /// c11's stores. The walk starts at `walkFrom` (by default the home folder
    /// when the store root is under it, else the top of the disk) and
    /// opens one name at a time relative to the folder before it, never
    /// through a link it has not judged, and the folder it returns is held
    /// open, so a folder put at the path after this check is never used
    /// (C11-716). One rule for what it meets (C11-715):
    ///
    /// - c11's own folders, at the store root and under it, must be
    ///   `expectedOwner`'s; a write or a tighten sets them to 0700. Folders
    ///   between the walk's start and the store root are left as they are.
    /// - The migration's own link (`C11Identity.Legacy.adoptedStoreRoot`), at
    ///   the store root or above it, leads to c11's own folder.
    /// - A link of root's above the store root is the system's layout and is
    ///   followed as a path is, unless it leads through a link of the user's.
    /// - Any other link, wherever it stands on the walk, must be
    ///   `expectedOwner`'s, and every link it leads through theirs or root's.
    ///   Past it, every folder must be one only `expectedOwner` can write to
    ///   (`expectedOwner`'s, no group or other write bit, no allow ACL), and
    ///   c11 never changes a folder's mode. Folders c11 makes there are 0700.
    ///   With `storeIsC11s` false (an operator's own folder) the walk starts
    ///   that way.
    /// - On a volume that keeps no owners (`volumeIgnoresOwnership`) owner,
    ///   mode and ACL mean nothing, so a folder there past a link is used as it
    ///   is and never changed. A link that sits on such a volume could have been
    ///   made by anyone, so the walk is refused unless its folder is on such a
    ///   volume too, and makes or changes nothing on the way.
    /// - Anything else is refused and nothing is made or changed.
    ///
    /// `tightensFolder` false leaves the mode of `folder` itself to the caller
    /// (`LaunchPromptStore` judges it first). `inspect` stands in for what a
    /// link is, by its path, so a test can see a link another account owns,
    /// which a test cannot make.
    static func openStoreFolder(
        _ folder: URL,
        storeRoot: URL,
        access: StoreAccess,
        walkFrom start: URL? = nil,
        storeIsC11s: Bool = true,
        tightensFolder: Bool = true,
        expectedOwner: uid_t = getuid(),
        volumeIgnoresOwnership: @escaping (Int32) -> Bool = PrivateFileWriter.volumeIgnoresOwnership,
        inspect: ((String) -> stat?)? = nil
    ) throws -> StoreFolder? {
        let root = lexical(storeRoot)
        let target = lexical(folder)
        guard target.path == root.path || target.path.hasPrefix(root.path + "/") else {
            throw DirectoryError.unsafeDirectory(target.path)
        }
        let anchor = lexical(start ?? walkStart(for: root))
        let anchorPrefix = anchor.path == "/" ? "/" : anchor.path + "/"
        guard root.path.hasPrefix(anchorPrefix), root.path != anchor.path else {
            throw DirectoryError.unsafeDirectory(root.path)
        }
        if access == .write { try createMissingPrivateDirectories(at: anchor) }
        let opened = open(anchor.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard opened >= 0 else {
            if errno == ENOENT, access != .write { return nil }
            throw posixError()
        }
        var walk = StoreWalk(access: access, expectedOwner: expectedOwner,
                             ignoresOwnership: volumeIgnoresOwnership, inspect: inspect,
                             folder: Descriptor(opened), path: anchor.path, c11Owns: storeIsC11s)
        for name in root.pathComponents.dropFirst(anchor.pathComponents.count).dropLast() {
            guard try walk.step(into: name, at: .aboveRoot) else { return nil }
        }
        let below = Array(target.pathComponents.dropFirst(root.pathComponents.count))
        walk.tightens = tightensFolder || !below.isEmpty
        guard try walk.step(into: root.lastPathComponent, at: .root) else { return nil }
        for (index, name) in below.enumerated() {
            walk.tightens = tightensFolder || index < below.count - 1
            guard try walk.step(into: name, at: .belowRoot) else { return nil }
        }
        let ignoresOwnership = volumeIgnoresOwnership(walk.folder.raw)
        if walk.passedOwnerlessLink, !ignoresOwnership {
            throw DirectoryError.unsafeLinkedFolder(target.path)
        }
        // The folder's name as the caller gave it, so the paths it lists and
        // reports read the way they did before (`standardizedFileURL` turns
        // `/private/var` into `/var`).
        let checked = StoreFolder(handle: walk.folder, url: folder, ignoresOwnership: ignoresOwnership,
                                  isC11s: walk.c11Owns, isReachedThroughLink: walk.lastWasLink,
                                  changedMode: walk.changedMode)
        #if DEBUG
        folderCheckedForTesting?(folder)
        #endif
        return checked
    }

    /// `openStoreFolder` for a write, which always gives a folder or throws.
    static func storeFolderForWriting(
        _ folder: URL,
        storeRoot: URL,
        walkFrom start: URL? = nil,
        storeIsC11s: Bool = true
    ) throws -> StoreFolder {
        guard let opened = try openStoreFolder(folder, storeRoot: storeRoot, access: .write,
                                               walkFrom: start, storeIsC11s: storeIsC11s) else {
            throw DirectoryError.unsafeDirectory(lexical(folder).path)
        }
        return opened
    }

    #if DEBUG
    /// Runs after a walk has checked a folder and before c11 uses it, with the
    /// folder as the caller named it, so a test can put another folder there
    /// in between.
    static var folderCheckedForTesting: ((URL) -> Void)? {
        get { testSeams.withLock { $0.folderChecked } }
        set { testSeams.withLock { $0.folderChecked = newValue } }
    }

    /// Folders a test treats as on a volume that keeps no owners, with all
    /// beneath them, matched on a descriptor's current path.
    static var foldersKeepingNoOwnersForTesting: [String] {
        get { testSeams.withLock { $0.foldersKeepingNoOwners } }
        set { testSeams.withLock { $0.foldersKeepingNoOwners = newValue } }
    }

    private struct TestSeams {
        var folderChecked: ((URL) -> Void)?
        var foldersKeepingNoOwners: [String] = []
    }

    /// Walks run on any thread while a test sets these.
    private static let testSeams = TestSeamLock()

    private final class TestSeamLock: @unchecked Sendable {
        private let lock = NSLock()
        private var seams = TestSeams()
        func withLock<T>(_ body: (inout TestSeams) -> T) -> T {
            lock.lock()
            defer { lock.unlock() }
            return body(&seams)
        }
    }
    #endif

    /// `url`'s path with `.` and `..` taken out by name. Unlike
    /// `standardizedFileURL`, which drops `/private` only from a path that
    /// exists, it reads the same before a folder is made and after.
    static func lexical(_ url: URL) -> URL {
        var parts: [Substring] = []
        for part in url.path.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(part)
        }
        return URL(fileURLWithPath: "/" + parts.joined(separator: "/"), isDirectory: true)
    }

    /// Where a walk starts by default: the home folder when the store root is
    /// under it, so a link between the two is walked too; else the top of the
    /// disk, so no link on the way goes unjudged.
    static func walkStart(for root: URL) -> URL {
        let home = lexical(URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true))
        if home.path != "/", lexical(root).path.hasPrefix(home.path + "/") { return home }
        return URL(fileURLWithPath: "/", isDirectory: true)
    }

    #if DEBUG
    // Check-only forms, for tests: every store uses the folder `openStoreFolder` returns, never a path again.
    /// Checks a folder c11 reached through a link of the user's, and changes
    /// nothing (C11-715). It must be a folder `expectedOwner` owns, with no
    /// group or other write bit and no allow ACL, so no other account can put
    /// a file in it. With `followLink`, `url` must be a link `expectedOwner`
    /// owns, every link met on the way to the folder must be theirs or root's,
    /// and the folder it leads to is the one checked; without it, a link at
    /// `url` is refused. On a volume that ignores ownership owner, mode and ACL
    /// say nothing, so the folder is used as it is. Runs the store walk
    /// (`openStoreFolder`) with the folder as the operator's own.
    static func verifyFolderOthersCannotWrite(
        at url: URL,
        followLink: Bool,
        expectedOwner: uid_t = getuid(),
        volumeIgnoresOwnership: @escaping (Int32) -> Bool = PrivateFileWriter.volumeIgnoresOwnership,
        inspect: ((String) -> stat?)? = nil
    ) throws {
        let path = lexical(url)
        let refusal = DirectoryError.unsafeLinkedFolder(path.path)
        let checked: StoreFolder?
        do {
            checked = try openStoreFolder(path, storeRoot: path, access: .read, storeIsC11s: false,
                                          expectedOwner: expectedOwner,
                                          volumeIgnoresOwnership: volumeIgnoresOwnership, inspect: inspect)
        } catch is DirectoryError {
            throw refusal
        }
        guard let checked, checked.isReachedThroughLink == followLink else { throw refusal }
    }

    /// Whether every link met while resolving `path` from the top, one name
    /// at a time, belongs to `owner` or to root, so no other account decides
    /// where the path leads (C11-715), on the walk's own resolver. False for a
    /// path that leads nowhere or through more than 32 links, and for one
    /// that passes a link on a volume that keeps no owners and ends on one
    /// that does.
    static func linksOnTheWayAreTrusted(
        _ path: String,
        owner: uid_t,
        inspect: ((String) -> stat?)? = nil
    ) -> Bool {
        let top = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard top >= 0 else { return false }
        var walk = StoreWalk(access: .read, expectedOwner: owner, ignoresOwnership: volumeIgnoresOwnership,
                             inspect: inspect, folder: Descriptor(top), path: "", c11Owns: false)
        guard let end = try? walk.resolve(path, refusal: .unsafeLinkedFolder(path), lastMayBeAFile: true) else {
            return false
        }
        return !walk.passedOwnerlessLink || volumeIgnoresOwnership(end.raw)
    }
    #endif

    /// `lstat`, as a value: what the path itself is, never what it leads to.
    static func linkInfo(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    /// An open descriptor, closed with its last reference.
    final class Descriptor {
        let raw: Int32
        init(_ raw: Int32) { self.raw = raw }
        deinit { Darwin.close(raw) }
    }

    /// A store folder the walk checked, held open (C11-716). Every read,
    /// write, listing and removal in it goes through its descriptor, so a
    /// folder put at its path after the check is never used.
    final class StoreFolder {
        /// The folder's path as asked for, through any link: for messages, and
        /// for callers that hand a file's path on.
        let url: URL
        /// The folder's volume keeps no owners: owner, mode and ACL mean nothing there.
        let ignoresOwnership: Bool
        /// c11 may set this folder's mode: false once the walk passed a link of the user's.
        let isC11s: Bool
        /// The folder's own name was a link the walk followed.
        let isReachedThroughLink: Bool
        /// The walk set a folder's mode on its way.
        let changedMode: Bool
        private let handle: Descriptor

        fileprivate init(handle: Descriptor, url: URL, ignoresOwnership: Bool, isC11s: Bool,
                         isReachedThroughLink: Bool, changedMode: Bool) {
            self.handle = handle
            self.url = url
            self.ignoresOwnership = ignoresOwnership
            self.isC11s = isC11s
            self.isReachedThroughLink = isReachedThroughLink
            self.changedMode = changedMode
        }

        var descriptor: Int32 { handle.raw }

        func fileURL(_ name: String) -> URL { url.appendingPathComponent(name, isDirectory: false) }

        /// Writes `name` here with exactly `mode` (0600 unless the caller needs
        /// an executable of its own, 0700), through an exclusive no-follow
        /// temporary file renamed over it, so a link at `name` is replaced,
        /// never followed.
        func write(_ data: Data, named name: String, mode: mode_t = 0o600) throws {
            try requirePlainName(name)
            let temporary = ".c11-state.\(UUID().uuidString).tmp"
            let file = try makeTemporaryFile(named: temporary)
            var fileIsOpen = true
            var temporaryExists = true
            defer {
                if fileIsOpen { Darwin.close(file) }
                if temporaryExists { unlinkat(descriptor, temporary, 0) }
            }
            try PrivateFileWriter.fill(file, with: data, mode: mode)
            let closeResult = Darwin.close(file)
            fileIsOpen = false
            guard closeResult == 0 else { throw PrivateFileWriter.posixError() }
            guard renameat(descriptor, temporary, descriptor, name) == 0 else { throw PrivateFileWriter.posixError() }
            temporaryExists = false
        }

        /// Reads `name` here as a private file (`readPrivateFile`): never
        /// through a link, never one another account could have written,
        /// unless the folder's volume keeps no owners.
        func read(named name: String, maxBytes: Int) throws -> Data {
            guard maxBytes >= 0 else { throw ReadError.invalidSizeLimit }
            try requirePlainName(name)
            let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard file >= 0 else {
                if errno == ELOOP { throw ReadError.unsafeFile }
                throw PrivateFileWriter.posixError()
            }
            defer { Darwin.close(file) }
            return try PrivateFileWriter.readOpenedPrivateFile(file, maxBytes: maxBytes, ignoresOwnership: ignoresOwnership)
        }

        /// `name` here is a file `read(named:)` would take; reads none of it.
        func holdsPrivateFile(named name: String) -> Bool {
            guard (try? requirePlainName(name)) != nil else { return false }
            let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard file >= 0 else { return false }
            defer { Darwin.close(file) }
            return (try? PrivateFileWriter.checkOpenedPrivateFile(file, ignoresOwnership: ignoresOwnership)) != nil
        }

        /// What `name` here is, never what it leads to.
        func info(named name: String) -> stat? {
            guard (try? requirePlainName(name)) != nil else { return nil }
            var info = stat()
            return fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info : nil
        }

        func contains(_ name: String) -> Bool { info(named: name) != nil }

        /// This folder's path with every link resolved, when no other account
        /// can change what that path leads to: for a helper c11 writes here
        /// and something later runs by its path (C11-716). Every folder from
        /// the top of the disk down to this one must be root's or
        /// `expectedOwner`'s with no allow ACL; none may let another account
        /// add, rename or remove an entry, except a sticky folder above this
        /// one, and the path must still lead here. Nil when this folder or any
        /// folder above it is on a volume that keeps no owners, where nothing
        /// says who may change a folder.
        func pathNoOtherAccountCanChange(
            expectedOwner: uid_t = getuid(),
            volumeIgnoresOwnership: (Int32) -> Bool = PrivateFileWriter.volumeIgnoresOwnership
        ) -> String? {
            guard !ignoresOwnership, let path = PrivateFileWriter.currentPath(of: descriptor) else { return nil }
            var here = stat()
            guard fstat(descriptor, &here) == 0 else { return nil }
            var folders = ["/"]
            var prefix = ""
            for part in path.split(separator: "/") {
                prefix += "/" + part
                folders.append(prefix)
            }
            for (index, folder) in folders.enumerated() {
                let opened = Darwin.open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard opened >= 0 else { return nil }
                defer { Darwin.close(opened) }
                var info = stat()
                guard fstat(opened, &info) == 0, info.st_uid == 0 || info.st_uid == expectedOwner,
                      !volumeIgnoresOwnership(opened) else { return nil }
                let isLast = index == folders.count - 1
                if info.st_mode & mode_t(0o022) != 0 {
                    guard !isLast, info.st_mode & mode_t(0o1000) != 0 else { return nil }
                }
                guard (try? PrivateFileWriter.hasExtendedAllowACL(opened)) == false else { return nil }
                if isLast, info.st_dev != here.st_dev || info.st_ino != here.st_ino { return nil }
            }
            return path
        }

        /// The names in this folder, `.` and `..` left out.
        func names() throws -> [String] {
            // Its own open of the folder, so the listing's position is not shared.
            let listing = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard listing >= 0 else { throw PrivateFileWriter.posixError() }
            guard let stream = fdopendir(listing) else {
                let error = PrivateFileWriter.posixError()
                Darwin.close(listing)
                throw error
            }
            defer { closedir(stream) }
            var names: [String] = []
            while let entry = readdir(stream) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                    String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                }
                if name != ".", name != ".." { names.append(name) }
            }
            return names
        }

        /// Removes the file `name` here. A link is removed, never followed.
        @discardableResult
        func remove(named name: String) -> Bool {
            guard (try? requirePlainName(name)) != nil else { return false }
            return unlinkat(descriptor, name, 0) == 0
        }

        /// Opens `name` here, never through a link at that name.
        func open(named name: String, flags: Int32, mode: mode_t = 0o600) -> Int32 {
            guard (try? requirePlainName(name)) != nil else {
                errno = EINVAL
                return -1
            }
            let file = openat(descriptor, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, mode)
            guard file >= 0 else { return -1 }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                Darwin.close(file)
                errno = PrivateFileWriter.notARegularFile
                return -1
            }
            return file
        }

        private func requirePlainName(_ name: String) throws {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
                throw DirectoryError.unsafeDirectory(fileURL(name).path)
            }
        }

        /// An exclusive, no-follow, 0600 file `name` here. A folder that
        /// carries an allow ACL could pass an inheritable entry to it as it is
        /// made, and only `openx_np` gives a file an empty ACL as it is made;
        /// it takes a path. So in such a folder (c11 refuses one past a user's
        /// link, so it is c11's own) the file is made by path and then
        /// confirmed to be in this folder, or removed and refused.
        private func makeTemporaryFile(named name: String) throws -> Int32 {
            #if os(macOS)
            if (try? PrivateFileWriter.hasExtendedAllowACL(descriptor)) != false {
                let path = fileURL(name)
                let file = try PrivateFileWriter.openPrivateTemporaryFile(at: path)
                var made = stat()
                var here = stat()
                guard fstat(file, &made) == 0,
                      fstatat(descriptor, name, &here, AT_SYMLINK_NOFOLLOW) == 0,
                      made.st_dev == here.st_dev, made.st_ino == here.st_ino else {
                    Darwin.close(file)
                    unlink(path.path)
                    throw DirectoryError.unsafeLinkedFolder(url.path)
                }
                return file
            }
            #endif
            let file = openat(descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard file >= 0 else { throw PrivateFileWriter.posixError() }
            return file
        }
    }

    /// One walk down to a store folder (`openStoreFolder`), and the resolver
    /// it follows links with: each name is opened relative to the folder
    /// before it, a folder with `O_NOFOLLOW`, a link as itself (`openLink`), so a
    /// link's owner and target come from the one link the walk holds.
    private struct StoreWalk {
        enum Place { case aboveRoot, root, belowRoot }

        let access: StoreAccess
        let expectedOwner: uid_t
        let ignoresOwnership: (Int32) -> Bool
        let inspect: ((String) -> stat?)?
        /// The folder the walk stands in, and its path through any links.
        var folder: Descriptor
        var path: String
        /// The same folder's path with every link resolved, for `inspect`.
        var physicalPath: String
        /// Whether c11 may set the mode of its folders from here: false for the
        /// operator's own path, and once the walk passed a link of the user's.
        var c11Owns: Bool
        /// Once the walk passed a link of the user's, every folder from there
        /// on must be one no other account can write to.
        var pastUsersLink = false
        /// A link the resolver followed was the user's, not root's.
        var resolvedUsersLink = false
        /// Whether a write or a tighten sets c11's own folder at this step to 0700.
        var tightens = true
        /// A link the walk followed sat on a volume that keeps no owners.
        var passedOwnerlessLink = false
        var links = 0
        var changedMode = false
        var lastWasLink = false

        init(access: StoreAccess, expectedOwner: uid_t, ignoresOwnership: @escaping (Int32) -> Bool,
             inspect: ((String) -> stat?)?, folder: Descriptor, path: String, c11Owns: Bool) {
            self.access = access
            self.expectedOwner = expectedOwner
            self.ignoresOwnership = ignoresOwnership
            self.inspect = inspect
            self.folder = folder
            self.path = path == "/" ? "" : path
            self.physicalPath = self.path
            self.c11Owns = c11Owns
        }

        /// Steps into `name`. False when it is missing and the walk may not
        /// make it. A name that changes kind while the walk looks at it is
        /// looked at again, a few times.
        mutating func step(into name: String, at place: Place) throws -> Bool {
            let named = path + "/" + name
            for _ in 0..<4 {
                let opened = openat(folder.raw, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if opened >= 0 {
                    try enter(Descriptor(opened), name: name, at: place, made: false)
                    return true
                }
                let openError = errno
                var info = stat()
                if fstatat(folder.raw, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                    guard errno == ENOENT else { throw PrivateFileWriter.posixError() }
                    guard access == .write else { return false }
                    try refuseChangesPastAnOwnerlessLink(folder, named)
                    if mkdirat(folder.raw, name, mode_t(0o700)) == 0 {
                        let made = openat(folder.raw, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        guard made >= 0 else { throw PrivateFileWriter.posixError() }
                        try enter(Descriptor(made), name: name, at: place, made: true)
                        return true
                    }
                    guard errno == EEXIST else { throw PrivateFileWriter.posixError() }
                    continue
                }
                switch info.st_mode & mode_t(S_IFMT) {
                case mode_t(S_IFLNK):
                    if try follow(name, at: place) { return true }
                case mode_t(S_IFDIR):
                    guard openError == ELOOP || openError == ENOTDIR || openError == ENOENT else {
                        throw POSIXError(POSIXErrorCode(rawValue: openError) ?? .EIO)
                    }
                default:
                    throw DirectoryError.unsafeDirectory(named)
                }
            }
            throw DirectoryError.unsafeDirectory(named)
        }

        /// Judges a folder the walk opened and stands in it. A folder c11 made
        /// is c11's to set wherever it stands, except on a volume that keeps no
        /// owners, where there is nothing to set; above the store root it is
        /// left as `mkdirat` made it.
        private mutating func enter(_ next: Descriptor, name: String, at place: Place, made: Bool) throws {
            let named = path + "/" + name
            if made {
                if place != .aboveRoot, c11Owns || !ignoresOwnership(next.raw) {
                    try checkOwnFolder(next, named, setTo: 0o700)
                }
            } else if pastUsersLink || (!c11Owns && place != .aboveRoot) {
                try checkOthersCannotWrite(next, named)
            } else if place != .aboveRoot {
                try checkOwnFolder(next, named, setTo: access == .read || !tightens ? nil : 0o700)
            }
            folder = next
            path = named
            physicalPath += "/" + name
            lastWasLink = false
        }

        /// Follows the link `name`. False when it is no longer a link.
        private mutating func follow(_ name: String, at place: Place) throws -> Bool {
            let named = path + "/" + name
            let refusal = DirectoryError.unsafeLinkedFolder(named)
            let opened = PrivateFileWriter.openLink(name, in: folder.raw)
            guard opened >= 0 else {
                if errno == ENOENT { return false }
                throw PrivateFileWriter.posixError()
            }
            let link = Descriptor(opened)
            var own = stat()
            guard fstat(link.raw, &own) == 0 else { throw PrivateFileWriter.posixError() }
            guard own.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK) else { return false }
            let info = inspect?(physicalPath + "/" + name) ?? own
            let target = try Self.readLink(link)
            if ignoresOwnership(folder.raw) { passedOwnerlessLink = true }

            // The migration's own link: its folder is c11's, judged by the one
            // rule for that link, on what the walk holds.
            if place != .belowRoot {
                let parent = folder.raw
                let physical = physicalPath
                let inspect = self.inspect
                let adopted = C11Identity.Legacy.adoptedStoreRoot(
                    URL(fileURLWithPath: named), uid: expectedOwner,
                    inspect: { candidate in
                        let last = (candidate as NSString).lastPathComponent
                        if last == name { return info }
                        if let inspect { return inspect(physical + "/" + last) }
                        var sibling = stat()
                        return fstatat(parent, last, &sibling, AT_SYMLINK_NOFOLLOW) == 0 ? sibling : nil
                    },
                    destination: { _ in target })
                if let adopted {
                    let sibling = adopted.lastPathComponent
                    let real = openat(folder.raw, sibling, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard real >= 0 else { throw refusal }
                    let next = Descriptor(real)
                    if c11Owns {
                        try checkOwnFolder(next, named, setTo: place == .root && access != .read && tightens ? 0o700 : nil)
                    } else {
                        try checkOthersCannotWrite(next, named)
                    }
                    folder = next
                    path = named
                    physicalPath += "/" + sibling
                    lastWasLink = true
                    return true
                }
            }

            // Above the store root, a link of root's (`/var`, `/tmp`, or one an
            // administrator made) is the system's layout, followed as a path
            // is followed, unless it leads on through a link of the user's.
            if place == .aboveRoot, info.st_uid == 0 {
                links += 1
                resolvedUsersLink = false
                let reached = try resolve(target, from: folder, refusal: refusal, lastMayBeAFile: false)
                if resolvedUsersLink {
                    c11Owns = false
                    pastUsersLink = true
                }
                if pastUsersLink { try checkOthersCannotWrite(reached, named) }
                folder = reached
                path = named
                lastWasLink = false
                return true
            }
            guard info.st_uid == expectedOwner else { throw refusal }
            links += 1
            let start = folder
            let reached = try resolve(target, from: start, refusal: refusal, lastMayBeAFile: false)
            c11Owns = false
            pastUsersLink = true
            try checkOthersCannotWrite(reached, named)
            folder = reached
            path = named
            lastWasLink = true
            return true
        }

        /// Resolves `target` the way the system resolves a path: a relative
        /// target from `start`, an absolute one from the top, `..` from where
        /// the walk stands. Every link on the way must be `expectedOwner`'s or
        /// root's, and there may be at most 32. `physicalPath` follows along.
        /// With `lastMayBeAFile`, the last name may be something other than a
        /// folder and the folder holding it is returned.
        mutating func resolve(_ target: String, from start: Descriptor? = nil, refusal: DirectoryError,
                              lastMayBeAFile: Bool) throws -> Descriptor {
            var current = start ?? folder
            var pending = target.split(separator: "/").map(String.init)
            if target.hasPrefix("/") {
                current = try Self.openTop()
                physicalPath = ""
            }
            while !pending.isEmpty {
                let name = pending.removeFirst()
                if name == "." { continue }
                if name == ".." {
                    let up = openat(current.raw, "..", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                    guard up >= 0 else { throw refusal }
                    current = Descriptor(up)
                    physicalPath = (physicalPath as NSString).deletingLastPathComponent
                    if physicalPath == "/" { physicalPath = "" }
                    continue
                }
                let opened = openat(current.raw, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if opened >= 0 {
                    current = Descriptor(opened)
                    physicalPath += "/" + name
                    continue
                }
                var info = stat()
                guard fstatat(current.raw, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw refusal }
                guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK) else {
                    if lastMayBeAFile, pending.isEmpty { return current }
                    throw refusal
                }
                let linkOpened = PrivateFileWriter.openLink(name, in: current.raw)
                guard linkOpened >= 0 else { throw refusal }
                let link = Descriptor(linkOpened)
                var own = stat()
                guard fstat(link.raw, &own) == 0, own.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK) else { throw refusal }
                let owner = (inspect?(physicalPath + "/" + name) ?? own).st_uid
                links += 1
                guard links <= 32, owner == expectedOwner || owner == 0 else { throw refusal }
                if owner != 0 { resolvedUsersLink = true }
                if ignoresOwnership(current.raw) { passedOwnerlessLink = true }
                let next = try Self.readLink(link)
                if next.hasPrefix("/") {
                    current = try Self.openTop()
                    physicalPath = ""
                }
                pending = next.split(separator: "/").map(String.init) + pending
            }
            return current
        }

        /// c11's own folder: `expectedOwner`'s, set to `mode` when given.
        private mutating func checkOwnFolder(_ next: Descriptor, _ named: String, setTo mode: mode_t?) throws {
            var info = stat()
            guard fstat(next.raw, &info) == 0 else { throw PrivateFileWriter.posixError() }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR), info.st_uid == expectedOwner else {
                throw DirectoryError.unsafeDirectory(named)
            }
            if let mode, info.st_mode & mode_t(0o7777) != mode {
                try refuseChangesPastAnOwnerlessLink(next, named)
                guard fchmod(next.raw, mode) == 0 else { throw PrivateFileWriter.posixError() }
                changedMode = true
            }
        }

        /// Past a link that sat on a volume that keeps no owners, which any
        /// account could have written, the walk makes and changes nothing on a
        /// volume that keeps owners: it is refused there at the end anyway.
        private func refuseChangesPastAnOwnerlessLink(_ here: Descriptor, _ named: String) throws {
            if passedOwnerlessLink, !ignoresOwnership(here.raw) {
                throw DirectoryError.unsafeLinkedFolder(named)
            }
        }

        /// A folder past a link of the user's: `expectedOwner`'s, with no group
        /// or other write bit and no allow ACL, unless its volume keeps no owners.
        private func checkOthersCannotWrite(_ next: Descriptor, _ named: String) throws {
            let refusal = DirectoryError.unsafeLinkedFolder(named)
            var info = stat()
            guard fstat(next.raw, &info) == 0 else { throw PrivateFileWriter.posixError() }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw refusal }
            if ignoresOwnership(next.raw) { return }
            guard info.st_uid == expectedOwner, info.st_mode & mode_t(0o022) == 0 else { throw refusal }
            if try PrivateFileWriter.hasExtendedAllowACL(next.raw) { throw refusal }
        }

        private static func openTop() throws -> Descriptor {
            let top = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard top >= 0 else { throw PrivateFileWriter.posixError() }
            return Descriptor(top)
        }

        private static func readLink(_ link: Descriptor) throws -> String {
            var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
            let count = buffer.withUnsafeMutableBufferPointer { bytes in
                bytes.baseAddress!.withMemoryRebound(to: CChar.self, capacity: bytes.count) {
                    #if os(macOS)
                    freadlink(link.raw, $0, bytes.count)
                    #else
                    readlinkat(link.raw, "", $0, bytes.count)
                    #endif
                }
            }
            guard count > 0 else { throw PrivateFileWriter.posixError() }
            return String(decoding: buffer.prefix(count), as: UTF8.self)
        }
    }

    /// Where `descriptor` is now, every link resolved.
    static func currentPath(of descriptor: Int32) -> String? {
        #if os(macOS)
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
        let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        #else
        guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\(descriptor)") else {
            return nil
        }
        #endif
        return path.hasPrefix("/") ? path : nil
    }

    /// Opens the link `name` in `folder` itself, never what it leads to, so
    /// its owner and target come from the one link held.
    fileprivate static func openLink(_ name: String, in folder: Int32) -> Int32 {
        #if os(macOS)
        return openat(folder, name, O_RDONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC)
        #else
        return openat(folder, name, 0o10000000 /* O_PATH */ | O_NOFOLLOW | O_CLOEXEC)
        #endif
    }

    /// The error a store open gives for something that is not a regular file.
    fileprivate static var notARegularFile: Int32 {
        #if os(macOS)
        return EFTYPE
        #else
        return EINVAL
        #endif
    }

    /// Whether the volume holding `descriptor` ignores ownership: mounted with
    /// "Ignore ownership on this volume", or FAT or exFAT, which keep no owners.
    static func volumeIgnoresOwnership(_ descriptor: Int32) -> Bool {
        #if DEBUG
        let keepingNoOwners = foldersKeepingNoOwnersForTesting
        if !keepingNoOwners.isEmpty, let path = currentPath(of: descriptor),
           keepingNoOwners.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            return true
        }
        #endif
        #if os(macOS)
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0 else { return false }
        if volume.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) != 0 { return true }
        let type = withUnsafeBytes(of: volume.f_fstypename) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        return type == "msdos" || type == "exfat"
        #else
        return false
        #endif
    }

    /// Creates any missing folders on the way to `url` 0700 and leaves existing
    /// ones untouched (an operator-chosen `--out` folder may be `~/Desktop`).
    static func createMissingPrivateDirectories(at url: URL) throws {
        let path = url.standardizedFileURL.path
        var info = stat()
        if lstat(path, &info) == 0 || path == "/" { return }
        guard errno == ENOENT else { throw posixError() }
        let parent = url.standardizedFileURL.deletingLastPathComponent()
        if parent.path != path {
            try createMissingPrivateDirectories(at: parent)
        }
        if mkdir(path, mode_t(0o700)) != 0, errno != EEXIST { throw posixError() }
    }

    /// Writes an operator-requested copy (`state save --out`, `snapshot --out`)
    /// 0600 through `write(_:to:)`. Missing parents are created 0700; an
    /// existing parent keeps its mode. A file or symlink at `url` is replaced
    /// by the rename and never followed. An empty folder at `url` is removed
    /// with `rmdir` and replaced; a folder with anything in it is refused and
    /// left exactly as it was.
    static func writeCopy(_ data: Data, to url: URL) throws {
        try createMissingPrivateDirectories(at: url.deletingLastPathComponent())
        var info = stat()
        if lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) {
            guard rmdir(url.path) == 0 else {
                if errno == ENOTEMPTY || errno == EEXIST {
                    throw CopyError.destinationIsNonEmptyDirectory(url.path)
                }
                throw posixError()
            }
        }
        try write(data, to: url)
    }

    /// Writes one of c11's own store files (`~/.cmuxterm`, `~/.c11`) 0600 into
    /// the folder the store walk opens (`openStoreFolder`), with the folder as
    /// the store root. `tightenFolder` false is for an operator's own folder:
    /// c11 makes its missing parts, changes no folder's mode, and writes only
    /// where no other account can add or swap a file (C11H-364 L17, L18;
    /// C11-715).
    static func writePrivateStore(_ data: Data, to url: URL, tightenFolder: Bool = true) throws {
        let folder = url.deletingLastPathComponent()
        try storeFolderForWriting(folder, storeRoot: folder, storeIsC11s: tightenFolder)
            .write(data, named: url.lastPathComponent)
    }

    private static func verifyOwnedDirectory(
        path: String,
        expectedOwner: uid_t,
        chmodTo mode: mode_t?
    ) throws {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            if errno == ELOOP || errno == ENOTDIR { throw DirectoryError.unsafeDirectory(path) }
            throw posixError()
        }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              info.st_uid == expectedOwner else {
            throw DirectoryError.unsafeDirectory(path)
        }
        if let mode, info.st_mode & mode_t(0o7777) != mode {
            guard fchmod(descriptor, mode) == 0 else { throw posixError() }
        }
    }

    /// Writes `data` to `url` with exactly `mode` (0600 unless a caller needs
    /// an executable of its own, 0700) through an exclusive no-follow temporary
    /// file renamed over `url`, so a link at `url` is replaced, never followed.
    static func write(_ data: Data, to url: URL, mode: mode_t = 0o600, refusingVolumeKeepingNoOwners: Bool = false) throws {
        let temporaryURL = url.deletingLastPathComponent()
            .appendingPathComponent(".c11-state.\(UUID().uuidString).tmp")
        let descriptor = try openPrivateTemporaryFile(at: temporaryURL)

        var descriptorIsOpen = true
        var temporaryFileExists = true
        defer {
            if descriptorIsOpen { Darwin.close(descriptor) }
            if temporaryFileExists { unlink(temporaryURL.path) }
        }
        // Judged on the file itself, so a folder changed after an earlier
        // check by path is judged where the file really lands (C11-729).
        if refusingVolumeKeepingNoOwners, volumeIgnoresOwnership(descriptor) {
            throw ReadError.volumeKeepsNoOwners
        }

        try fill(descriptor, with: data, mode: mode)

        let closeResult = Darwin.close(descriptor)
        descriptorIsOpen = false
        guard closeResult == 0 else { throw posixError() }
        guard rename(temporaryURL.path, url.path) == 0 else { throw posixError() }
        temporaryFileExists = false
    }

    /// Gives a new file of c11's no extended ACL and exactly `mode`, then
    /// writes `data` to it and syncs it.
    fileprivate static func fill(_ descriptor: Int32, with data: Data, mode: mode_t) throws {
        #if os(macOS)
        guard let emptyACL = acl_init(0) else { throw posixError() }
        defer { acl_free(UnsafeMutableRawPointer(emptyACL)) }
        if acl_set_fd_np(descriptor, emptyACL, ACL_TYPE_EXTENDED) != 0,
           !isACLUnsupported(errno) {
            throw posixError()
        }
        #endif
        guard fchmod(descriptor, mode) == 0 else { throw posixError() }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(
                    descriptor,
                    bytes.baseAddress!.advanced(by: offset),
                    bytes.count - offset
                )
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw posixError() }
                offset += count
            }
        }
        guard fsync(descriptor) == 0 else { throw posixError() }
    }

    static func openPrivateTemporaryFile(at url: URL) throws -> Int32 {
        #if !os(macOS)
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw posixError() }
        return descriptor
        #else
        guard let emptyACL = acl_init(0) else { throw posixError() }
        defer { acl_free(UnsafeMutableRawPointer(emptyACL)) }

        var flagset: acl_flagset_t?
        guard acl_get_flagset_np(UnsafeMutableRawPointer(emptyACL), &flagset) == 0,
              let flagset else {
            throw posixError()
        }
        guard acl_add_flag_np(flagset, ACL_FLAG_NO_INHERIT) == 0 else { throw posixError() }

        guard let fileSecurity = filesec_init() else { throw posixError() }
        defer { filesec_free(fileSecurity) }

        var aclValue: acl_t? = emptyACL
        guard filesec_set_property(fileSecurity, FILESEC_ACL, &aclValue) == 0 else { throw posixError() }
        var mode = mode_t(0o600)
        guard filesec_set_property(fileSecurity, FILESEC_MODE, &mode) == 0 else { throw posixError() }

        let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC
        let descriptor = openx_np(url.path, flags, fileSecurity)
        guard descriptor < 0 else { return descriptor }
        if errno == EINVAL || isACLUnsupported(errno) {
            let fallbackDescriptor = open(url.path, flags, mode_t(0o600))
            guard fallbackDescriptor >= 0 else { throw posixError() }
            return fallbackDescriptor
        }
        throw posixError()
        #endif
    }

    /// Reads a regular file, never through a link at its own name, of at most
    /// `maxBytes`. It must be the user's, with no group or other write bit and
    /// no allow ACL, and not on a volume that keeps no owners, where that
    /// proves nothing (C11-729). Only a read in a store folder the walk judged
    /// (`StoreFolder.read`) takes a file on such a volume as it is (C11-718).
    static func readPrivateFile(at url: URL, maxBytes: Int) throws -> Data {
        guard maxBytes >= 0 else { throw ReadError.invalidSizeLimit }

        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ELOOP { throw ReadError.unsafeFile }
            throw posixError()
        }
        defer { Darwin.close(descriptor) }
        // Owner and mode mean nothing there: on a disk set to ignore ownership
        // every file reads as the reader's own (C11-729).
        if volumeIgnoresOwnership(descriptor) { throw ReadError.volumeKeepsNoOwners }
        return try readOpenedPrivateFile(descriptor, maxBytes: maxBytes, ignoresOwnership: false)
    }

    /// Refuses a private file c11 would keep by path in `folder` when that
    /// folder is on a volume that keeps no owners, where any account could
    /// change it, as `readPrivateFile` refuses to read one (C11-729). A
    /// folder that does not exist is left to the write, which fails there.
    static func requireOwnersKept(in folder: URL) throws {
        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return }
        defer { Darwin.close(descriptor) }
        if volumeIgnoresOwnership(descriptor) { throw ReadError.volumeKeepsNoOwners }
    }

    /// The checks and the bounded read `readPrivateFile` makes, on a file
    /// already opened without following a link at its name.
    fileprivate static func readOpenedPrivateFile(_ descriptor: Int32, maxBytes: Int, ignoresOwnership: Bool) throws -> Data {
        let info = try checkOpenedPrivateFile(descriptor, ignoresOwnership: ignoresOwnership)
        guard info.st_size >= 0 else { throw ReadError.unsafeFile }
        guard info.st_size <= off_t(maxBytes) else { throw ReadError.tooLarge }

        var data = Data()
        if info.st_size > 0 {
            data.reserveCapacity(Int(info.st_size))
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let remaining = maxBytes - data.count
            let bytesToRead = remaining == Int.max ? buffer.count : min(buffer.count, remaining + 1)
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress!, bytesToRead)
            }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw posixError() }
            guard count > 0 else { return data }
            guard count <= remaining else { throw ReadError.tooLarge }
            data.append(contentsOf: buffer.prefix(count))
        }
    }

    /// A regular file, and unless its volume keeps no owners the user's, with
    /// no group or other write bit and no allow ACL.
    fileprivate static func checkOpenedPrivateFile(_ descriptor: Int32, ignoresOwnership: Bool) throws -> stat {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw ReadError.unsafeFile }
        if !ignoresOwnership {
            guard info.st_uid == getuid(), info.st_mode & mode_t(0o022) == 0 else { throw ReadError.unsafeFile }
            if try hasExtendedAllowACL(descriptor) { throw ReadError.unsafeFile }
        }
        return info
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func isACLUnsupported(_ error: Int32) -> Bool {
        error == ENOTSUP || error == EOPNOTSUPP
    }

    fileprivate static func hasExtendedAllowACL(_ descriptor: Int32) throws -> Bool {
        #if !os(macOS)
        return false   // Linux has no extended allow ACLs; mode and owner are checked above
        #else
        guard let acl = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT || isACLUnsupported(errno) { return false }
            throw posixError()
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }

        var entry: acl_entry_t?
        var result = acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry)
        if result < 0 {
            if errno == EINVAL { return false }
            throw posixError()
        }

        while result == 0 {
            guard let currentEntry = entry else { throw POSIXError(.EIO) }
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(currentEntry, &tag) == 0 else { throw posixError() }
            if tag == ACL_EXTENDED_ALLOW { return true }

            result = acl_get_entry(acl, ACL_NEXT_ENTRY.rawValue, &entry)
            if result < 0 {
                if errno == EINVAL { return false }
                throw posixError()
            }
        }
        return false
        #endif
    }
}
