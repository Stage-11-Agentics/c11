// C11-317: split out of CLI/c11.swift by scripts/split-cli.py.
import Foundation
import CryptoKit
import Darwin
import SQLite3
#if canImport(LocalAuthentication)
import LocalAuthentication
#endif
#if canImport(Security)
import Security
#endif
#if canImport(Sentry)
import Sentry
#endif

struct ClaudeHookParsedInput {
    let rawInput: String
    let object: [String: Any]?
    let sessionId: String?
    let cwd: String?
    let transcriptPath: String?
}

struct ClaudeHookSessionRecord: Codable {
    var sessionId: String
    var workspaceId: String
    var surfaceId: String
    var cwd: String?
    var pid: Int?
    var lastSubtitle: String?
    var lastBody: String?
    var startedAt: TimeInterval
    var updatedAt: TimeInterval

    /// On-disk keys of `~/.c11/claude-hook-sessions.json`, pinned so renaming a
    /// Swift property (e.g. `surfaceId`) never changes the file format.
    private enum CodingKeys: String, CodingKey {
        case sessionId = "sessionId"
        case workspaceId = "workspaceId"
        case surfaceId = "surfaceId"
        case cwd = "cwd"
        case pid = "pid"
        case lastSubtitle = "lastSubtitle"
        case lastBody = "lastBody"
        case startedAt = "startedAt"
        case updatedAt = "updatedAt"
    }
}

struct ClaudeHookSessionStoreFile: Codable {
    var version: Int = 1
    var sessions: [String: ClaudeHookSessionRecord] = [:]
}

final class ClaudeHookSessionStore {
    static func defaultStateFile(home: URL) -> URL {
        C11Identity.claudeHookStateFile(home: home)
    }
    private static let maxStateAgeSeconds: TimeInterval = 60 * 60 * 24 * 7

    private let statePath: String
    /// The default `~/.c11` folder is tightened to 0700; an operator's
    /// `CMUX_CLAUDE_HOOK_STATE_PATH` folder only gets its missing parts, and
    /// is used only if it is theirs and others cannot write to it.
    private let tightensStateFolder: Bool
    let fileManager: FileManager
    private let decoder = JSONDecoder()
    let encoder = JSONEncoder()

    enum NonBlockingLookup {
        case found(ClaudeHookSessionRecord)
        case missing
        case unavailable
    }

    init(
        processEnv: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) {
        if let overridePath = processEnv["CMUX_CLAUDE_HOOK_STATE_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overridePath.isEmpty {
            self.statePath = NSString(string: overridePath).expandingTildeInPath
            self.tightensStateFolder = false
        } else {
            let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            self.statePath = Self.defaultStateFile(home: home).path
            self.tightensStateFolder = true
        }
        self.fileManager = fileManager
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    }

    func lookup(sessionId: String) throws -> ClaudeHookSessionRecord? {
        let normalized = normalizeSessionId(sessionId)
        guard !normalized.isEmpty else { return nil }
        return try withLockedState { state in
            state.sessions[normalized]
        }
    }

    /// Journal observers may run on Claude's synchronous hook deadline. Never
    /// wait behind another hook's state-store writer on this path: a contended
    /// lock is an unavailable owner lookup, so the caller spools its already
    /// constructed structural draft and returns neutral hook output.
    func lookupNonBlocking(sessionId: String) -> NonBlockingLookup {
        let normalized = normalizeSessionId(sessionId)
        guard !normalized.isEmpty else { return .missing }
        // A lookup makes nothing: with no state folder there is no state. The
        // lock file is created in an existing folder only once it passes the
        // same check a write makes (C11-715), and in the folder checked (C11-716).
        let opened: PrivateFileWriter.StoreFolder?
        do { opened = try openStateFolder(.tighten) } catch { return .unavailable }
        guard let folder = opened else { return .missing }
        let fd = openLockFile(in: folder)
        guard fd >= 0 else { return .unavailable }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return .unavailable }
        defer { _ = flock(fd, LOCK_UN) }
        let state = loadUnlocked(from: folder)
        guard let record = state.sessions[normalized] else { return .missing }
        return .found(record)
    }

    func upsert(
        sessionId: String,
        workspaceId: String,
        surfaceId: String,
        cwd: String?,
        pid: Int? = nil,
        lastSubtitle: String? = nil,
        lastBody: String? = nil
    ) throws {
        let normalized = normalizeSessionId(sessionId)
        guard !normalized.isEmpty else { return }
        try withLockedState { state in
            let now = Date().timeIntervalSince1970
            var record = state.sessions[normalized] ?? ClaudeHookSessionRecord(
                sessionId: normalized,
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                cwd: nil,
                pid: nil,
                lastSubtitle: nil,
                lastBody: nil,
                startedAt: now,
                updatedAt: now
            )
            record.workspaceId = workspaceId
            if !surfaceId.isEmpty {
                record.surfaceId = surfaceId
            }
            if let cwd = normalizeOptional(cwd) {
                record.cwd = cwd
            }
            if let pid {
                record.pid = pid
            }
            if let subtitle = normalizeOptional(lastSubtitle) {
                record.lastSubtitle = subtitle
            }
            if let body = normalizeOptional(lastBody) {
                record.lastBody = body
            }
            record.updatedAt = now
            state.sessions[normalized] = record
        }
    }

    func consume(
        sessionId: String?,
        workspaceId: String?,
        surfaceId: String?
    ) throws -> ClaudeHookSessionRecord? {
        let normalizedSessionId = normalizeOptional(sessionId)
        let normalizedWorkspace = normalizeOptional(workspaceId)
        let normalizedSurface = normalizeOptional(surfaceId)
        return try withLockedState { state in
            if let normalizedSessionId,
               let removed = state.sessions.removeValue(forKey: normalizedSessionId) {
                return removed
            }

            guard let fallback = fallbackRecord(
                sessions: Array(state.sessions.values),
                workspaceId: normalizedWorkspace,
                surfaceId: normalizedSurface
            ) else {
                return nil
            }
            state.sessions.removeValue(forKey: fallback.sessionId)
            return fallback
        }
    }

    private func fallbackRecord(
        sessions: [ClaudeHookSessionRecord],
        workspaceId: String?,
        surfaceId: String?
    ) -> ClaudeHookSessionRecord? {
        if let surfaceId {
            let matches = sessions.filter { $0.surfaceId == surfaceId }
            return matches.max(by: { $0.updatedAt < $1.updatedAt })
        }
        if let workspaceId {
            let matches = sessions.filter { $0.workspaceId == workspaceId }
            if matches.count == 1 {
                return matches[0]
            }
        }
        return nil
    }

    /// The state folder is checked once and held: the lock, the read and the
    /// write all land in that folder, however long the lock wait, so a folder
    /// put at its path meanwhile is never used (C11-716).
    private func withLockedState<T>(_ body: (inout ClaudeHookSessionStoreFile) throws -> T) throws -> T {
        guard let folder = try openStateFolder(.write) else {
            throw CLIError(message: "Failed to open Claude hook state folder: \(stateFolderURL.path)")
        }
        let lockPath = statePath + ".lock"
        let fd = openLockFile(in: folder)
        if fd < 0 {
            throw CLIError(message: "Failed to open Claude hook state lock: \(lockPath)")
        }
        defer { Darwin.close(fd) }

        if flock(fd, LOCK_EX) != 0 {
            throw CLIError(message: "Failed to lock Claude hook state: \(lockPath)")
        }
        defer { _ = flock(fd, LOCK_UN) }

        var state = loadUnlocked(from: folder)
        pruneExpired(&state)
        let result = try body(&state)
        try saveUnlocked(state, to: folder)
        return result
    }

    private var stateFolderURL: URL { URL(fileURLWithPath: statePath).deletingLastPathComponent() }
    private var stateFileName: String { URL(fileURLWithPath: statePath).lastPathComponent }

    private func loadUnlocked(from folder: PrivateFileWriter.StoreFolder) -> ClaudeHookSessionStoreFile {
        // Read as a private file: never through a link, never one another
        // account could have written.
        guard let data = try? folder.read(named: stateFileName, maxBytes: 32 << 20),
              let decoded = try? decoder.decode(ClaudeHookSessionStoreFile.self, from: data) else {
            return ClaudeHookSessionStoreFile()
        }
        return decoded
    }

    private func saveUnlocked(_ state: ClaudeHookSessionStoreFile, to folder: PrivateFileWriter.StoreFolder) throws {
        let data = try encoder.encode(state)
        // Agent text: folder 0700, file 0600 (C11H-364 L18).
        try folder.write(data, named: stateFileName)
    }

    /// The state folder by the store walk. The default `~/.c11` is c11's; the
    /// operator's own path gets its missing parts, no folder's mode changes,
    /// and agent text is written only where no other account can add or swap
    /// a file (C11-715).
    private func openStateFolder(_ access: PrivateFileWriter.StoreAccess) throws -> PrivateFileWriter.StoreFolder? {
        try PrivateFileWriter.openStoreFolder(stateFolderURL, storeRoot: stateFolderURL, access: access,
                                              storeIsC11s: tightensStateFolder)
    }

    /// Opens (creating it 0600) the lock beside the state file, in the folder
    /// checked, never through a link at the lock's own name (C11-715).
    private func openLockFile(in folder: PrivateFileWriter.StoreFolder) -> Int32 {
        folder.open(named: stateFileName + ".lock", flags: O_CREAT | O_RDWR, mode: mode_t(S_IRUSR | S_IWUSR))
    }

    private func pruneExpired(_ state: inout ClaudeHookSessionStoreFile) {
        let now = Date().timeIntervalSince1970
        let cutoff = now - Self.maxStateAgeSeconds
        state.sessions = state.sessions.filter { _, record in
            record.updatedAt >= cutoff
        }
    }

    private func normalizeSessionId(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalizeOptional(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }
}
