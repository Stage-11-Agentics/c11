import Darwin
import Foundation

enum PrivateFileWriter {
    enum ReadError: LocalizedError, Equatable {
        case invalidSizeLimit
        case unsafeFile
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .invalidSizeLimit:
                return String(localized: "browser.state.file.invalidSizeLimit", defaultValue: "State file size limit must be nonnegative")
            case .unsafeFile:
                return String(localized: "browser.state.file.unsafeWithACL", defaultValue: "State file must be a regular file (not a symlink) owned by the current user, not writable by group or others, and without allow ACLs")
            case .tooLarge:
                return String(localized: "browser.state.file.tooLarge", defaultValue: "State file exceeds the maximum allowed size")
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
    /// No other link is followed. Returns the roots it changed.
    @discardableResult
    static func tightenExistingStoreRoots(_ roots: [URL], expectedOwner: uid_t = getuid()) -> [URL] {
        var changed: [URL] = []
        for root in roots {
            let standardized = root.standardizedFileURL
            var path = standardized.path
            var info = stat()
            guard lstat(path, &info) == 0 else { continue }
            if info.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK) {
                guard let adopted = C11Identity.Legacy.adoptedStoreRoot(standardized, uid: expectedOwner) else { continue }
                path = adopted.path
                guard lstat(path, &info) == 0 else { continue }
            }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
                  info.st_mode & mode_t(0o7777) != mode_t(0o700) else { continue }
            do {
                try verifyOwnedDirectory(path: path, expectedOwner: expectedOwner, chmodTo: 0o700)
                changed.append(root)
            } catch {
                continue
            }
        }
        return changed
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

    /// Makes `folder`, which is `storeRoot` or a folder under it, ready for one
    /// of c11's own stores under the home folder (`~/.c11-snapshots`, `~/.c11`,
    /// `~/.cmuxterm`), walking down from `storeRoot`. One rule for links on
    /// that walk (C11-715):
    ///
    /// - A real folder is c11's: it must be `expectedOwner`'s and is set to 0700.
    /// - The store root may be the link first-launch migration makes to the
    ///   folder it adopted (`C11Identity.Legacy.adoptedStoreRoot`). That folder
    ///   is c11's too, and is treated as if it stood at the root.
    /// - Any other link `expectedOwner` owns, at the root or below it, is the
    ///   user's: it is followed only to a folder `expectedOwner` owns that no
    ///   other account can write to (`verifyFolderOthersCannotWrite`), and c11
    ///   never changes the mode of that folder or of any folder already under
    ///   it. Folders c11 creates there are 0700.
    /// - Anything else is refused and nothing is created or changed.
    ///
    /// Missing parents of `storeRoot` are created 0700; existing ones are left
    /// as they are.
    static func ensurePrivateStoreDirectory(
        at folder: URL,
        storeRoot: URL,
        expectedOwner: uid_t = getuid(),
        volumeIgnoresOwnership: (Int32) -> Bool = PrivateFileWriter.volumeIgnoresOwnership
    ) throws {
        try walkStore(folder, storeRoot: storeRoot, create: true, expectedOwner: expectedOwner,
                      volumeIgnoresOwnership: volumeIgnoresOwnership)
    }

    /// Whether `folder` (`storeRoot` or a folder under it) may be read, by the
    /// rule `ensurePrivateStoreDirectory` writes by, without creating or
    /// changing anything (C11-715). A folder that does not exist yet is
    /// readable: there is nothing in it. A refused one is not, so nothing
    /// another account could have put there is read. A folder c11 owns must
    /// be `expectedOwner`'s too, though a read never changes its mode.
    static func storeFolderIsReadable(
        _ folder: URL,
        storeRoot: URL,
        expectedOwner: uid_t = getuid(),
        volumeIgnoresOwnership: (Int32) -> Bool = PrivateFileWriter.volumeIgnoresOwnership
    ) -> Bool {
        (try? walkStore(folder, storeRoot: storeRoot, create: false, expectedOwner: expectedOwner,
                        volumeIgnoresOwnership: volumeIgnoresOwnership)) != nil
    }

    private static func walkStore(
        _ folder: URL,
        storeRoot: URL,
        create: Bool,
        expectedOwner: uid_t,
        volumeIgnoresOwnership: (Int32) -> Bool
    ) throws {
        let root = storeRoot.standardizedFileURL
        let target = folder.standardizedFileURL
        guard target.path == root.path || target.path.hasPrefix(root.path + "/") else {
            throw DirectoryError.unsafeDirectory(target.path)
        }
        if create { try createMissingPrivateDirectories(at: root.deletingLastPathComponent()) }
        var cursor = root
        guard var c11Owns = try prepareStoreFolder(
            cursor, isStoreRoot: true, c11Owns: true, create: create, expectedOwner: expectedOwner,
            volumeIgnoresOwnership: volumeIgnoresOwnership) else { return }
        for name in target.pathComponents.dropFirst(root.pathComponents.count) {
            cursor = cursor.appendingPathComponent(name, isDirectory: true)
            guard let next = try prepareStoreFolder(
                cursor, isStoreRoot: false, c11Owns: c11Owns, create: create, expectedOwner: expectedOwner,
                volumeIgnoresOwnership: volumeIgnoresOwnership) else { return }
            c11Owns = next
        }
    }

    /// One step of the store walk. `c11Owns` is false once the walk has passed
    /// a link of the user's. Returns it for the next step, or nil when a
    /// read meets a folder that does not exist yet.
    private static func prepareStoreFolder(
        _ url: URL,
        isStoreRoot: Bool,
        c11Owns: Bool,
        create: Bool,
        expectedOwner: uid_t,
        volumeIgnoresOwnership: (Int32) -> Bool
    ) throws -> Bool? {
        let path = url.path
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT else { throw posixError() }
            guard create else { return nil }
            if mkdir(path, mode_t(0o700)) == 0 {
                // c11 made it, so it is c11's to set, wherever it stands; on a
                // volume that keeps no owners (`volumeIgnoresOwnership`) there
                // is nothing to set, and c11 changes nothing there.
                if c11Owns || !folderIsOnAVolumeThatIgnoresOwnership(path, volumeIgnoresOwnership) {
                    try verifyOwnedDirectory(path: path, expectedOwner: expectedOwner, chmodTo: 0o700)
                }
                return c11Owns
            }
            // Raced by our own process: judge what is there now.
            guard errno == EEXIST, lstat(path, &info) == 0 else { throw posixError() }
        }
        switch info.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFDIR):
            if !c11Owns {
                try verifyFolderOthersCannotWrite(at: url, followLink: false, expectedOwner: expectedOwner,
                                                  volumeIgnoresOwnership: volumeIgnoresOwnership)
            } else {
                // c11's own folder: set 0700 by a write, only checked by a read.
                try verifyOwnedDirectory(path: path, expectedOwner: expectedOwner, chmodTo: create ? 0o700 : nil)
            }
            return c11Owns
        case mode_t(S_IFLNK):
            if isStoreRoot, let adopted = C11Identity.Legacy.adoptedStoreRoot(url, uid: expectedOwner) {
                if create { try verifyOwnedDirectory(path: adopted.path, expectedOwner: expectedOwner, chmodTo: 0o700) }
                return true
            }
            try verifyFolderOthersCannotWrite(at: url, followLink: true, expectedOwner: expectedOwner,
                                              volumeIgnoresOwnership: volumeIgnoresOwnership)
            return false
        default:
            throw DirectoryError.unsafeDirectory(path)
        }
    }

    /// Checks a folder c11 reached through a link of the user's, and changes
    /// nothing (C11-715). It must be a folder `expectedOwner` owns, with no
    /// group or other write bit and no allow ACL, so no other account can put
    /// a file in it. With `followLink`, `url` must be a link `expectedOwner`
    /// owns, every link met on the way to the folder must be theirs or root's
    /// (`linksOnTheWayAreTrusted`), and the folder it leads to is the one
    /// checked; without it, a link at `url` is refused.
    ///
    /// On a volume that ignores ownership (`volumeIgnoresOwnership`), every
    /// account has the owner's rights whatever the mode says, so owner, mode
    /// and ACL say nothing there. A user's link to such a disk is their
    /// choice: c11 writes there without judging or changing any of them,
    /// which is no weaker than before this check existed. It reads there by
    /// the same choice, so a snapshot another account replaced on such a disk
    /// is restored like one the user wrote.
    static func verifyFolderOthersCannotWrite(
        at url: URL,
        followLink: Bool,
        expectedOwner: uid_t = getuid(),
        volumeIgnoresOwnership: (Int32) -> Bool = PrivateFileWriter.volumeIgnoresOwnership,
        inspect: (String) -> stat? = PrivateFileWriter.linkInfo
    ) throws {
        let path = url.standardizedFileURL.path
        let refusal = DirectoryError.unsafeLinkedFolder(path)
        if followLink {
            var link = stat()
            guard lstat(path, &link) == 0 else { throw posixError() }
            guard link.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK),
                  link.st_uid == expectedOwner,
                  linksOnTheWayAreTrusted(path, owner: expectedOwner, inspect: inspect) else {
                throw refusal
            }
        }
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | (followLink ? 0 : O_NOFOLLOW))
        guard descriptor >= 0 else {
            if errno == ELOOP || errno == ENOTDIR || errno == ENOENT { throw refusal }
            throw posixError()
        }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw refusal }
        if volumeIgnoresOwnership(descriptor) { return }
        guard info.st_uid == expectedOwner, info.st_mode & mode_t(0o022) == 0 else { throw refusal }
        if try hasExtendedAllowACL(descriptor) { throw refusal }
    }

    /// Whether every link met while resolving `path`, one name at a time,
    /// belongs to `owner` or to root, so no other account decides where the
    /// path leads (C11-715). False for a path that leads nowhere or through
    /// more than 32 links. `inspect` is `lstat`; a test passes its own to see
    /// a link another account owns, which a test cannot make.
    static func linksOnTheWayAreTrusted(
        _ path: String,
        owner: uid_t,
        inspect: (String) -> stat? = PrivateFileWriter.linkInfo
    ) -> Bool {
        var pending = path.split(separator: "/").map(String.init)
        var resolved = ""
        var links = 0
        while !pending.isEmpty {
            let name = pending.removeFirst()
            if name == "." { continue }
            if name == ".." {
                resolved = (resolved as NSString).deletingLastPathComponent
                if resolved == "/" { resolved = "" }
                continue
            }
            let candidate = resolved + "/" + name
            guard let info = inspect(candidate) else { return false }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK) else {
                resolved = candidate
                continue
            }
            links += 1
            guard links <= 32,
                  info.st_uid == owner || info.st_uid == 0,
                  let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) else {
                return false
            }
            if target.hasPrefix("/") { resolved = "" }
            pending = target.split(separator: "/").map(String.init) + pending
        }
        return true
    }

    /// `lstat`, as a value: what the path itself is, never what it leads to.
    static func linkInfo(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    private static func folderIsOnAVolumeThatIgnoresOwnership(
        _ path: String,
        _ volumeIgnoresOwnership: (Int32) -> Bool
    ) -> Bool {
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        return volumeIgnoresOwnership(descriptor)
    }

    /// Whether the volume holding `descriptor` ignores ownership: mounted with
    /// "Ignore ownership on this volume", or FAT or exFAT, which keep no owners.
    static func volumeIgnoresOwnership(_ descriptor: Int32) -> Bool {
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

    /// Writes one of c11's own store files (`~/.cmuxterm`, `~/.c11`): the
    /// folder is the store root (`ensurePrivateStoreDirectory`, or only its
    /// missing parts when `tightenFolder` is false, for an operator's override
    /// path), then the file is written 0600 through `write(_:to:)`
    /// (C11H-364 L17, L18).
    static func writePrivateStore(_ data: Data, to url: URL, tightenFolder: Bool = true) throws {
        let folder = url.deletingLastPathComponent()
        if tightenFolder {
            try ensurePrivateStoreDirectory(at: folder, storeRoot: folder)
        } else {
            try createMissingPrivateDirectories(at: folder)
        }
        try write(data, to: url)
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
    static func write(_ data: Data, to url: URL, mode: mode_t = 0o600) throws {
        let temporaryURL = url.deletingLastPathComponent()
            .appendingPathComponent(".c11-state.\(UUID().uuidString).tmp")
        let descriptor = try openPrivateTemporaryFile(at: temporaryURL)

        var descriptorIsOpen = true
        var temporaryFileExists = true
        defer {
            if descriptorIsOpen { Darwin.close(descriptor) }
            if temporaryFileExists { unlink(temporaryURL.path) }
        }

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

        let closeResult = Darwin.close(descriptor)
        descriptorIsOpen = false
        guard closeResult == 0 else { throw posixError() }
        guard rename(temporaryURL.path, url.path) == 0 else { throw posixError() }
        temporaryFileExists = false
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
    /// no allow ACL, except on a volume that keeps no owners
    /// (`volumeIgnoresOwnership`), where owner, mode and ACL mean nothing and
    /// c11 reads what it wrote there as it is (C11-715).
    static func readPrivateFile(
        at url: URL,
        maxBytes: Int,
        volumeIgnoresOwnership: (Int32) -> Bool = PrivateFileWriter.volumeIgnoresOwnership
    ) throws -> Data {
        guard maxBytes >= 0 else { throw ReadError.invalidSizeLimit }

        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ELOOP { throw ReadError.unsafeFile }
            throw posixError()
        }
        defer { Darwin.close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw ReadError.unsafeFile }
        if !volumeIgnoresOwnership(descriptor) {
            guard info.st_uid == getuid(), info.st_mode & mode_t(0o022) == 0 else { throw ReadError.unsafeFile }
            if try hasExtendedAllowACL(descriptor) { throw ReadError.unsafeFile }
        }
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

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func isACLUnsupported(_ error: Int32) -> Bool {
        error == ENOTSUP || error == EOPNOTSUPP
    }

    private static func hasExtendedAllowACL(_ descriptor: Int32) throws -> Bool {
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
