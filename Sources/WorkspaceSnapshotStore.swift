import Foundation

/// ISO-8601 date formatter with fractional seconds (Trident I9). Phase 1
/// plan dictated "ISO-8601 with fractional seconds", but the default
/// `.iso8601` strategy drops subsecond precision — a `createdAt` from
/// `Date()` (nanosecond precision) re-serialised at second precision
/// breaks round-trip equality. Shared by both encode and decode sites in
/// the store and envelope Codable paths.
let workspaceSnapshotDateFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

/// Filesystem I/O for snapshot envelopes. Reads and writes stay in
/// `~/.c11-snapshots/`. c11 does not read `~/.c11-snapshots/` or
/// `~/.cmux-snapshots/`, so a c11 list cannot offer those files and a
/// c11 list cannot see c11's.
///
/// Writes go through `PrivateFileWriter`: a 0600 file from an exclusive
/// no-follow temporary file, renamed into a 0700 store. File names
/// are `<snapshot_id>.json` — the ULID stem is authoritative; renames on
/// disk would desync the envelope's `snapshot_id` and must be avoided.
///
/// Not `@MainActor`. Socket handlers call this off the main thread; tests
/// inject a `directoryOverride:` so the real home dir never leaks into
/// CI.
struct WorkspaceSnapshotStore: Sendable {

    private let currentDirectory: URL
    private let legacyDirectory: URL
    private let fileManager: FileManager

    init(
        currentDirectory: URL = WorkspaceSnapshotStore.defaultDirectory(),
        legacyDirectory: URL = WorkspaceSnapshotStore.defaultLegacyDirectory(),
        fileManager: FileManager = .default
    ) {
        self.currentDirectory = currentDirectory
        self.legacyDirectory = legacyDirectory
        self.fileManager = fileManager
    }

    // MARK: - Default locations

    /// `~/.c11-snapshots/`. Reads and writes land here.
    static func defaultDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        C11Identity.snapshotDirectory(home: home)
    }

    /// Same directory as `defaultDirectory`. The cmux and c11 snapshot
    /// trees are not a fallback.
    static func defaultLegacyDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        defaultDirectory(home: home)
    }

    /// `~/.c11-snapshots/sets/`. Where `c11 snapshot --all` manifests
    /// land. The `sets/` subdirectory is naturally excluded from
    /// per-snapshot enumeration: `enumerate(directory:source:)` uses
    /// non-recursive `contentsOfDirectory(...)` and filters on
    /// `.json` files at the top level only, so a sibling subdirectory
    /// does not appear in `list()`.
    func defaultSetsDirectory() -> URL {
        currentDirectory.appendingPathComponent("sets", isDirectory: true)
    }

    // MARK: - Write

    /// The store root (`~/.c11-snapshots`) and every folder under it are
    /// private: created 0700, an existing looser one tightened, a folder
    /// another account owns refused (C11H-364 L15). The migration's own link
    /// is followed as the store itself; a link the user made is followed to a
    /// folder only they can write to, whose mode c11 leaves alone
    /// (`PrivateFileWriter.openStoreFolder`, C11-715). The file is written
    /// into the folder that walk holds, never by path again (C11-716).
    private func ensureStoreDirectory(_ directory: URL) throws -> PrivateFileWriter.StoreFolder {
        try PrivateFileWriter.storeFolderForWriting(directory, storeRoot: currentDirectory)
    }

    /// Whether a folder of the store may be read: by the rule writes follow
    /// (`PrivateFileWriter.storeFolderIsReadable`, C11-715), so a store linked
    /// anywhere c11 would not write lists nothing and reads nothing.
    private func storeFolderIsReadable(_ folder: URL, root: URL) -> Bool {
        PrivateFileWriter.storeFolderIsReadable(folder, storeRoot: root)
    }

    /// A folder of the store opened for reading by that rule and held, so
    /// what is listed and read comes from the folder checked (C11-716). Nil
    /// when it does not exist; a refused folder throws `readFailed`.
    private func readableStoreFolder(_ folder: URL, root: URL) throws -> PrivateFileWriter.StoreFolder? {
        do {
            return try PrivateFileWriter.openStoreFolder(folder, storeRoot: root, access: .read)
        } catch {
            let path = folder.standardizedFileURL.path
            throw StoreError.readFailed(path, underlying: PrivateFileWriter.DirectoryError.unsafeLinkedFolder(path).description)
        }
    }

    private func isInsideStore(_ directory: URL) -> Bool {
        let root = currentDirectory.standardizedFileURL.path
        let path = directory.standardizedFileURL.path
        return path == root || path.hasPrefix(root + "/")
    }

    enum StoreError: Error, Equatable, CustomStringConvertible {
        case createDirectoryFailed(String, underlying: String)
        case encodeFailed(String)
        case writeFailed(String, underlying: String)
        case readFailed(String, underlying: String)
        case decodeFailed(String, underlying: String)
        case notFound(String)
        case invalidSnapshotId(String)
        case pathEscapesSnapshotRoots(String)

        var code: String {
            switch self {
            case .createDirectoryFailed:   return "snapshot_dir_create_failed"
            case .encodeFailed:            return "snapshot_encode_failed"
            case .writeFailed:             return "snapshot_write_failed"
            case .readFailed:              return "snapshot_read_failed"
            case .decodeFailed:            return "snapshot_decode_failed"
            case .notFound:                return "snapshot_not_found"
            case .invalidSnapshotId:       return "invalid_snapshot_id"
            case .pathEscapesSnapshotRoots: return "path_escapes_snapshot_roots"
            }
        }

        var description: String {
            switch self {
            case .createDirectoryFailed(let path, let err):
                return "snapshot dir create failed at \(path): \(err)"
            case .encodeFailed(let detail):
                return "snapshot encode failed: \(detail)"
            case .writeFailed(let path, let err):
                return "snapshot write failed at \(path): \(err)"
            case .readFailed(let path, let err):
                return "snapshot read failed at \(path): \(err)"
            case .decodeFailed(let path, let err):
                return "snapshot decode failed at \(path): \(err)"
            case .notFound(let id):
                return "snapshot id '\(id)' not found under ~/.c11-snapshots"
            case .invalidSnapshotId(let id):
                return "snapshot id '\(id)' is not a safe filename stem"
            case .pathEscapesSnapshotRoots(let path):
                return "resolved path '\(path)' escapes the snapshot roots"
            }
        }
    }

    // MARK: - Snapshot-id safety

    /// Grammar for a safe snapshot-id filename stem: at least one character,
    /// Crockford-base32-ish alphabet + a few delimiters, bounded length.
    /// Rejects path separators, `..`, dots, and anything that could escape
    /// the destination directory when appended verbatim.
    private static let safeSnapshotIdPattern: NSRegularExpression = {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: "^[A-Za-z0-9_-]{1,128}$", options: [])
    }()

    static func isSafeSnapshotId(_ candidate: String) -> Bool {
        let range = NSRange(location: 0, length: (candidate as NSString).length)
        return safeSnapshotIdPattern.firstMatch(in: candidate, options: [], range: range) != nil
    }

    /// Write `snapshot` to `<currentDirectory>/<snapshot.snapshot_id>.json`,
    /// or to an explicit path. Returns the resolved path. Atomic write;
    /// directory is created on demand.
    ///
    /// **Do not call this path from socket handlers.** An arbitrary
    /// `explicitPath` is an arbitrary-file-write primitive — a malicious
    /// agent could overwrite `~/.claude/settings.json` with snapshot
    /// JSON. No production caller passes a path outside the store:
    /// `c11 snapshot --out <path>` copies in the CLI process through
    /// `PrivateFileWriter.writeCopy`. A path outside the store gets the same
    /// rules here (0600, missing folders 0700, a non-empty folder refused).
    /// Socket handlers must call `writeToDefaultDirectory(_:)` instead.
    @discardableResult
    func write(_ snapshot: WorkspaceSnapshotFile, to explicitPath: URL? = nil) throws -> URL {
        let target: URL
        if let explicitPath {
            target = explicitPath
        } else {
            target = currentDirectory.appendingPathComponent("\(snapshot.snapshotId).json")
        }
        let parent = target.deletingLastPathComponent()
        let isStoreTarget = explicitPath == nil || isInsideStore(parent)
        var storeFolder: PrivateFileWriter.StoreFolder?
        do {
            if isStoreTarget {
                storeFolder = try ensureStoreDirectory(parent)
            } else {
                try PrivateFileWriter.createMissingPrivateDirectories(at: parent)
            }
        } catch {
            throw StoreError.createDirectoryFailed(parent.path, underlying: "\(error)")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(workspaceSnapshotDateFormatter.string(from: date))
        }
        let data: Data
        do {
            data = try encoder.encode(snapshot)
        } catch {
            throw StoreError.encodeFailed("\(error)")
        }
        do {
            // 0600 through an exclusive no-follow temporary file (C11H-364 L15).
            // An operator-named `--out` that is a non-empty folder is refused,
            // never deleted.
            if let storeFolder {
                try storeFolder.write(data, named: target.lastPathComponent)
            } else {
                try PrivateFileWriter.writeCopy(data, to: target)
            }
        } catch {
            throw StoreError.writeFailed(target.path, underlying: "\(error)")
        }
        return target
    }

    /// Socket-safe write: always lands at
    /// `<currentDirectory>/<snapshot_id>.json`. The snapshot id must be
    /// a safe filename stem; rejects anything that could traverse out of
    /// the destination directory (`..`, `/`, embedded dots, etc.).
    ///
    /// Socket handlers (`snapshot.create`) must go through here. An agent
    /// that can talk to the v2 socket cannot supply a caller-chosen path,
    /// so this primitive cannot be turned into an arbitrary-file-write
    /// vector.
    @discardableResult
    func writeToDefaultDirectory(_ snapshot: WorkspaceSnapshotFile) throws -> URL {
        guard WorkspaceSnapshotStore.isSafeSnapshotId(snapshot.snapshotId) else {
            throw StoreError.invalidSnapshotId(snapshot.snapshotId)
        }
        return try write(
            snapshot,
            to: currentDirectory.appendingPathComponent("\(snapshot.snapshotId).json")
        )
    }

    // MARK: - Set (manifest) I/O

    /// Atomic write for a `WorkspaceSnapshotSetFile` under
    /// `<currentDirectory>/sets/<set_id>.json`. Same date-encoding
    /// strategy as the per-workspace path (fractional seconds), same
    /// snapshot-id filename safety check (the set id must satisfy
    /// `isSafeSnapshotId`), atomic write semantics. The set itself
    /// references already-written per-workspace files; no inner
    /// snapshot data is duplicated here.
    @discardableResult
    func writeSet(_ set: WorkspaceSnapshotSetFile) throws -> URL {
        guard WorkspaceSnapshotStore.isSafeSnapshotId(set.setId) else {
            throw StoreError.invalidSnapshotId(set.setId)
        }
        let dir = defaultSetsDirectory()
        let target = dir.appendingPathComponent("\(set.setId).json")
        let folder: PrivateFileWriter.StoreFolder
        do {
            folder = try ensureStoreDirectory(dir)
        } catch {
            throw StoreError.createDirectoryFailed(dir.path, underlying: "\(error)")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(workspaceSnapshotDateFormatter.string(from: date))
        }
        let data: Data
        do {
            data = try encoder.encode(set)
        } catch {
            throw StoreError.encodeFailed("\(error)")
        }
        do {
            try folder.write(data, named: target.lastPathComponent)
        } catch {
            throw StoreError.writeFailed(target.path, underlying: "\(error)")
        }
        return target
    }

    /// Read a manifest by id. Looks under `<currentDirectory>/sets/`
    /// only (the legacy `~/.cmux-snapshots/` layout never had set files
    /// to begin with). Throws `.notFound` when no file exists.
    func readSet(byId setId: String) throws -> WorkspaceSnapshotSetFile {
        guard WorkspaceSnapshotStore.isSafeSnapshotId(setId) else {
            throw StoreError.invalidSnapshotId(setId)
        }
        let url = defaultSetsDirectory().appendingPathComponent("\(setId).json")
        guard let folder = try readableStoreFolder(defaultSetsDirectory(), root: currentDirectory),
              folder.contains(url.lastPathComponent) else {
            throw StoreError.notFound(setId)
        }
        let data: Data
        do {
            data = try Self.readStoreFile(url.lastPathComponent, in: folder)
        } catch {
            throw StoreError.readFailed(url.path, underlying: "\(error)")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = workspaceSnapshotDateFormatter.date(from: raw) {
                return date
            }
            let legacy = ISO8601DateFormatter()
            legacy.formatOptions = [.withInternetDateTime]
            if let date = legacy.date(from: raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected ISO-8601 date string, got '\(raw)'"
            )
        }
        do {
            return try decoder.decode(WorkspaceSnapshotSetFile.self, from: data)
        } catch {
            throw StoreError.decodeFailed(url.path, underlying: "\(error)")
        }
    }

    /// Whether a manifest with this id exists on disk. Used by the
    /// CLI's polymorphic `c11 restore <id>` to decide between
    /// `snapshot.restore` and `snapshot.restore_set`.
    func setManifestExists(id: String) -> Bool {
        guard WorkspaceSnapshotStore.isSafeSnapshotId(id),
              let folder = try? readableStoreFolder(defaultSetsDirectory(), root: currentDirectory) else { return false }
        return folder.contains("\(id).json")
    }

    /// Enumerate manifests under `<currentDirectory>/sets/`. Each row
    /// lists set id, path, capture time, inner snapshot count, and
    /// the c11 version captured. Sorted newest-first to match
    /// `list()`. Unreadable rows are silently skipped — the manifest
    /// listing is a discoverability aid, not the auth wire.
    func listSets() throws -> [WorkspaceSnapshotSetIndex] {
        let dir = defaultSetsDirectory()
        // Listed and read through the folder checked (C11-716).
        guard let folder = try? readableStoreFolder(dir, root: currentDirectory),
              let names = try? folder.names() else { return [] }
        var out: [WorkspaceSnapshotSetIndex] = []
        for name in names where !name.hasPrefix(".") {
            let url = folder.fileURL(name)
            guard url.pathExtension.lowercased() == "json",
                  let data = try? Self.readStoreFile(name, in: folder),
                  let root = try? JSONSerialization.jsonObject(with: data, options: []),
                  let dict = root as? [String: Any],
                  let setId = dict["set_id"] as? String, !setId.isEmpty,
                  let rawCreatedAt = dict["created_at"] as? String else {
                continue
            }
            let createdAt: Date
            if let d = workspaceSnapshotDateFormatter.date(from: rawCreatedAt) {
                createdAt = d
            } else {
                let legacy = ISO8601DateFormatter()
                legacy.formatOptions = [.withInternetDateTime]
                guard let d = legacy.date(from: rawCreatedAt) else { continue }
                createdAt = d
            }
            let count = (dict["snapshots"] as? [Any])?.count ?? 0
            let version = dict["c11_version"] as? String
            out.append(WorkspaceSnapshotSetIndex(
                setId: setId,
                path: url.path,
                createdAt: createdAt,
                snapshotCount: count,
                c11Version: version
            ))
        }
        out.sort { $0.createdAt > $1.createdAt }
        return out
    }

    // MARK: - Read

    /// Read and decode a snapshot from an absolute URL. Does not consult the
    /// id-based lookup — see `read(byId:)` for that. A path the operator
    /// names is read as given.
    func read(from url: URL) throws -> WorkspaceSnapshotFile {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw StoreError.readFailed(url.path, underlying: "\(error)")
        }
        return try decodeSnapshot(data, path: url.path)
    }

    private func decodeSnapshot(_ data: Data, path: String) throws -> WorkspaceSnapshotFile {
        let decoder = JSONDecoder()
        // Match the encoder: parse with fractional-seconds first, fall
        // back to second-precision for legacy `~/.cmux-snapshots/` files
        // written by the earlier pilot build.
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            if let date = workspaceSnapshotDateFormatter.date(from: raw) {
                return date
            }
            let legacy = ISO8601DateFormatter()
            legacy.formatOptions = [.withInternetDateTime]
            if let date = legacy.date(from: raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Expected ISO-8601 date string, got '\(raw)'"
            )
        }
        do {
            return try decoder.decode(WorkspaceSnapshotFile.self, from: data)
        } catch {
            throw StoreError.decodeFailed(path, underlying: "\(error)")
        }
    }

    /// Resolve an id to a path (current dir first, then legacy). Returns the
    /// first match. Throws `.notFound` when neither path exists.
    ///
    /// Validates the id against `isSafeSnapshotId`, then verifies the
    /// realpath after resolution lives under one of the configured
    /// snapshot roots. Belt and braces: the filename-stem check catches
    /// the common `"../../etc/passwd"` case, and the realpath check
    /// catches symlink escapes where the file name looks safe but the
    /// resolved file lives elsewhere on disk (e.g. a symlinked legacy
    /// directory pointing outside home).
    func resolvePath(byId snapshotId: String) throws -> URL {
        guard WorkspaceSnapshotStore.isSafeSnapshotId(snapshotId) else {
            throw StoreError.invalidSnapshotId(snapshotId)
        }
        let primary = currentDirectory.appendingPathComponent("\(snapshotId).json")
        if fileManager.fileExists(atPath: primary.path) {
            try assertStoreFolderIsReadable(currentDirectory, root: currentDirectory)
            try assertPathUnderSnapshotRoots(primary)
            return primary
        }
        let legacy = legacyDirectory.appendingPathComponent("\(snapshotId).json")
        if fileManager.fileExists(atPath: legacy.path) {
            try assertStoreFolderIsReadable(legacyDirectory, root: legacyDirectory)
            try assertPathUnderSnapshotRoots(legacy)
            return legacy
        }
        throw StoreError.notFound(snapshotId)
    }

    /// Read a snapshot by id, checking `~/.c11-snapshots/` then the legacy
    /// directory. Throws `.notFound` if neither has it. A file c11 wrote to
    /// its own store is read as a private file, through the folder the store
    /// walk checked and holds: never through a link, never one another
    /// account could have written (C11-715, C11-716).
    func read(byId snapshotId: String) throws -> WorkspaceSnapshotFile {
        guard WorkspaceSnapshotStore.isSafeSnapshotId(snapshotId) else {
            throw StoreError.invalidSnapshotId(snapshotId)
        }
        let name = "\(snapshotId).json"
        for directory in legacyDirectory == currentDirectory ? [currentDirectory] : [currentDirectory, legacyDirectory] {
            guard let folder = try readableStoreFolder(directory, root: directory), folder.contains(name) else { continue }
            let path = folder.fileURL(name).path
            let data: Data
            do {
                data = try Self.readStoreFile(name, in: folder)
            } catch {
                throw StoreError.readFailed(path, underlying: "\(error)")
            }
            return try decodeSnapshot(data, path: path)
        }
        throw StoreError.notFound(snapshotId)
    }

    private static func readStoreFile(_ name: String, in folder: PrivateFileWriter.StoreFolder) throws -> Data {
        try folder.read(named: name, maxBytes: Int.max)
    }

    /// Refuses a read from a folder `storeFolderIsReadable` turns down.
    private func assertStoreFolderIsReadable(_ folder: URL, root: URL) throws {
        guard storeFolderIsReadable(folder, root: root) else {
            let path = folder.standardizedFileURL.path
            throw StoreError.readFailed(path, underlying: PrivateFileWriter.DirectoryError.unsafeLinkedFolder(path).description)
        }
    }

    /// Verify that `url` resolves to a file under either `currentDirectory`
    /// or `legacyDirectory`. Uses `URL.standardized.resolvingSymlinksInPath()`
    /// on both sides so the comparison is on canonical paths, not string
    /// prefixes. Rejects escapes in two classes:
    ///
    /// 1. Lexical — a snapshot id containing `..` segments. The
    ///    `isSafeSnapshotId` pre-check normally filters these before we
    ///    ever get here, but the defence holds even if that filter is
    ///    bypassed.
    /// 2. Symlink — a file whose name looks safe but whose realpath
    ///    points outside the snapshot roots (e.g. a symlink farm inside
    ///    the legacy directory).
    private func assertPathUnderSnapshotRoots(_ url: URL) throws {
        let resolvedTarget = url.standardized.resolvingSymlinksInPath().path
        let roots = [currentDirectory, legacyDirectory].map {
            $0.standardized.resolvingSymlinksInPath().path
        }
        for root in roots {
            // Append a trailing separator to ensure `/a/b` does not match
            // `/a/bc`. Comparing the normalised forms of `$root + "/"`
            // against the resolved file path gives a proper containment
            // check.
            let rootWithSeparator = root.hasSuffix("/") ? root : root + "/"
            if resolvedTarget.hasPrefix(rootWithSeparator) {
                return
            }
        }
        throw StoreError.pathEscapesSnapshotRoots(resolvedTarget)
    }

    // MARK: - List

    /// Merge entries from the current directory + legacy directory into one
    /// list. Each entry carries its source. Sorted by `createdAt` descending
    /// (newest first) so `c11 list-snapshots` reads top-to-bottom.
    func list() throws -> [WorkspaceSnapshotIndex] {
        var result: [WorkspaceSnapshotIndex] = []
        result.append(contentsOf: enumerate(
            directory: currentDirectory,
            source: .current
        ))
        // Only walk the legacy path if it's not the same as the current —
        // test harnesses commonly override both to the same tmp dir.
        if legacyDirectory != currentDirectory {
            result.append(contentsOf: enumerate(
                directory: legacyDirectory,
                source: .legacy
            ))
        }
        result.sort { $0.createdAt > $1.createdAt }
        return result
    }

    /// Walk a directory and emit one `WorkspaceSnapshotIndex` per `.json`
    /// file. Decodable rows get `readability: .ok` with envelope fields
    /// populated; malformed rows emit `readability: .unreadable(reason)`
    /// with a best-effort id (filename stem) and `createdAt =
    /// .distantPast` so they sort to the bottom of the newest-first list
    /// (I8). Callers who want strict-mode reads call `read(from:)`
    /// directly; listing only surfaces per-file errors for the operator.
    ///
    /// Uses a `JSONSerialization`-based shallow decode that reads envelope
    /// keys (`snapshot_id`, `created_at`, `c11_version`, `origin`,
    /// `panel_count` or legacy `surface_count`) and probes
    /// `plan.workspace.title` + `plan.panels.count` (or legacy
    /// `plan.surfaces.count`) without materialising the full
    /// `WorkspaceApplyPlan`. `snapshot.list` gets slower as snapshots
    /// accumulate; a header-only summary keeps enumeration proportional to
    /// envelope size, not embedded plan size.
    private func enumerate(
        directory: URL,
        source: WorkspaceSnapshotIndex.Source
    ) -> [WorkspaceSnapshotIndex] {
        // Listed and read through the folder the store walk checked and holds
        // (C11-716), so the root may be the migration's link and a folder
        // swapped in after the check is never listed.
        guard let folder = try? readableStoreFolder(directory, root: directory),
              let names = try? folder.names() else { return [] }
        var out: [WorkspaceSnapshotIndex] = []
        for name in names where !name.hasPrefix(".") {
            let url = folder.fileURL(name)
            guard url.pathExtension.lowercased() == "json" else { continue }
            do {
                let summary = try readSummary(name, in: folder)
                out.append(WorkspaceSnapshotIndex(
                    snapshotId: summary.snapshotId,
                    path: url.path,
                    createdAt: summary.createdAt,
                    workspaceTitle: summary.workspaceTitle,
                    surfaceCount: summary.surfaceCount,
                    origin: summary.origin,
                    source: source,
                    readability: .ok
                ))
            } catch {
                // I8: surface unreadable files instead of silently dropping.
                // Best-effort id = filename stem (capped at 128 to keep the
                // plain-table column bounded); `Date.distantPast` keeps
                // unreadable rows at the bottom of the newest-first sort so
                // they don't bury healthy snapshots. A file literally
                // named `.json` has an empty stem; fall back to the full
                // filename so the row is still identifiable in the table.
                let rawStem = url.deletingPathExtension().lastPathComponent
                let stem = rawStem.isEmpty ? url.lastPathComponent : rawStem
                let snapshotId = String(stem.prefix(128))
                let rawReason = "\(error)"
                let reason = String(rawReason.prefix(160))
                out.append(WorkspaceSnapshotIndex(
                    snapshotId: snapshotId,
                    path: url.path,
                    createdAt: .distantPast,
                    workspaceTitle: nil,
                    surfaceCount: 0,
                    origin: .manual,
                    source: source,
                    readability: .unreadable(reason)
                ))
            }
        }
        return out
    }

    /// Header-only summary of a snapshot envelope. Cheaper than a full
    /// `WorkspaceApplyPlan` Codable decode: `JSONSerialization` still
    /// materialises the entire JSON object graph into `NSDictionary` /
    /// `NSArray`, but skips the `WorkspaceApplyPlan` decode (with its
    /// nested layout and per-surface metadata coercions). For plans with
    /// many surfaces or deep layouts the decode work is the dominant
    /// cost; for tiny snapshots the wins are modest. Kept private so
    /// callers can't confuse a summary with an envelope that carries a
    /// real `WorkspaceApplyPlan`.
    private struct SnapshotSummary {
        let snapshotId: String
        let createdAt: Date
        let workspaceTitle: String?
        let surfaceCount: Int
        let origin: WorkspaceSnapshotFile.Origin
    }

    /// Parse just the envelope-level fields + shallow workspace/surfaces
    /// probes. Falls back to the plan's `panels` (or legacy `surfaces`)
    /// count when the envelope's `panel_count` / `surface_count` is missing
    /// (legacy files written before P1 landed).
    /// Throws `StoreError.decodeFailed` on parse failure; the caller in
    /// `enumerate` drops throwing rows into the silent-skip bucket (I8
    /// will re-emit them as `unreadable` entries).
    private func readSummary(_ name: String, in folder: PrivateFileWriter.StoreFolder) throws -> SnapshotSummary {
        let url = folder.fileURL(name)
        let data: Data
        do {
            data = try Self.readStoreFile(name, in: folder)
        } catch {
            throw StoreError.readFailed(url.path, underlying: "\(error)")
        }
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw StoreError.decodeFailed(url.path, underlying: "\(error)")
        }
        guard let dict = root as? [String: Any] else {
            throw StoreError.decodeFailed(url.path, underlying: "root is not an object")
        }
        guard let rawId = dict["snapshot_id"] as? String, !rawId.isEmpty else {
            throw StoreError.decodeFailed(url.path, underlying: "missing snapshot_id")
        }
        guard let rawCreatedAt = dict["created_at"] as? String else {
            throw StoreError.decodeFailed(url.path, underlying: "missing created_at")
        }
        let createdAt: Date
        if let d = workspaceSnapshotDateFormatter.date(from: rawCreatedAt) {
            createdAt = d
        } else {
            let legacy = ISO8601DateFormatter()
            legacy.formatOptions = [.withInternetDateTime]
            if let d = legacy.date(from: rawCreatedAt) {
                createdAt = d
            } else {
                throw StoreError.decodeFailed(url.path, underlying: "invalid created_at '\(rawCreatedAt)'")
            }
        }
        let origin: WorkspaceSnapshotFile.Origin
        if let rawOrigin = dict["origin"] as? String,
           let parsed = WorkspaceSnapshotFile.Origin(rawValue: rawOrigin) {
            origin = parsed
        } else {
            origin = .manual
        }
        // Shallow plan probe: title + surfaces count via `[String: Any]`
        // navigation. Never instantiates the full Codable tree.
        let plan = dict["plan"] as? [String: Any]
        let workspaceTitle = (plan?["workspace"] as? [String: Any])?["title"] as? String
        // C11-337: `panels` / `panel_count` are canonical; the legacy
        // `surfaces` / `surface_count` spellings are accepted forever.
        let planPanels = (plan?["panels"] as? [Any]) ?? (plan?["surfaces"] as? [Any])
        let fallbackSurfaceCount = planPanels?.count ?? 0
        let surfaceCount = (dict["panel_count"] as? Int)
            ?? (dict["surface_count"] as? Int)
            ?? fallbackSurfaceCount
        return SnapshotSummary(
            snapshotId: rawId,
            createdAt: createdAt,
            workspaceTitle: workspaceTitle,
            surfaceCount: surfaceCount,
            origin: origin
        )
    }
}
