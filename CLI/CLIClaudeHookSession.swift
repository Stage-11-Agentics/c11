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
        // same check a write makes (C11-715).
        let folder = URL(fileURLWithPath: statePath).deletingLastPathComponent()
        guard PrivateFileWriter.linkInfo(folder.path) != nil else { return .missing }
        guard (try? ensureStateFolder()) != nil else { return .unavailable }
        let fd = openLockFile()
        guard fd >= 0 else { return .unavailable }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return .unavailable }
        defer { _ = flock(fd, LOCK_UN) }
        let state = loadUnlocked()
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

    private func withLockedState<T>(_ body: (inout ClaudeHookSessionStoreFile) throws -> T) throws -> T {
        try ensureStateFolder()
        let lockPath = statePath + ".lock"
        let fd = openLockFile()
        if fd < 0 {
            throw CLIError(message: "Failed to open Claude hook state lock: \(lockPath)")
        }
        defer { Darwin.close(fd) }

        if flock(fd, LOCK_EX) != 0 {
            throw CLIError(message: "Failed to lock Claude hook state: \(lockPath)")
        }
        defer { _ = flock(fd, LOCK_UN) }

        var state = loadUnlocked()
        pruneExpired(&state)
        let result = try body(&state)
        try saveUnlocked(state)
        return result
    }

    private func loadUnlocked() -> ClaudeHookSessionStoreFile {
        guard fileManager.fileExists(atPath: statePath) else {
            return ClaudeHookSessionStoreFile()
        }
        // Read as a private file: never through a link, never one another
        // account could have written.
        guard let data = try? PrivateFileWriter.readPrivateFile(at: URL(fileURLWithPath: statePath), maxBytes: 32 << 20),
              let decoded = try? decoder.decode(ClaudeHookSessionStoreFile.self, from: data) else {
            return ClaudeHookSessionStoreFile()
        }
        return decoded
    }

    private func saveUnlocked(_ state: ClaudeHookSessionStoreFile) throws {
        let stateURL = URL(fileURLWithPath: statePath)
        let data = try encoder.encode(state)
        // Agent text: folder 0700, file 0600 (C11H-364 L18).
        try PrivateFileWriter.writePrivateStore(data, to: stateURL, tightenFolder: tightensStateFolder)
    }

    private func ensureStateFolder() throws {
        let folder = URL(fileURLWithPath: statePath).deletingLastPathComponent()
        if tightensStateFolder {
            try PrivateFileWriter.ensurePrivateStoreDirectory(at: folder, storeRoot: folder)
        } else {
            // The operator's own path: c11 makes its missing parts and changes
            // no folder's mode, but writes agent text only where no other
            // account can add or swap a file (C11-715).
            try PrivateFileWriter.createMissingPrivateDirectories(at: folder)
            let isLink = PrivateFileWriter.linkInfo(folder.path)
                .map { $0.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK) } ?? false
            try PrivateFileWriter.verifyFolderOthersCannotWrite(at: folder, followLink: isLink)
        }
    }

    /// Opens (creating it 0600) the lock beside the state file, never through
    /// a link at the lock's own name (C11-715).
    private func openLockFile() -> Int32 {
        open(statePath + ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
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
