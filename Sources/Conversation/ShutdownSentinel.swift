import Foundation

/// Inverted dirty/clean shutdown sentinel for crash-recovery detection.
///
/// **Semantics** (from C11-24 architecture doc §"Crash recovery"):
/// - At launch, write `~/.c11/runtime/shutdown.<bundle_id>.dirty` containing
///   the launch timestamp.
/// - During termination: forced final scrape across all surfaces, write the
///   snapshot synchronously, **only after both succeed** replace the dirty
///   file with `~/.c11/runtime/shutdown.<bundle_id>.clean` containing the
///   clean-shutdown timestamp.
/// - On next launch, read prior-shutdown sentinel:
///   - `.clean` present → clean shutdown.
///   - `.dirty` present (or both missing) → crashed/sleep-killed/power-died/
///     kernel-panicked between launch and final-snapshot completion.
///
/// Bundle-scoping prevents debug/release/concurrent c11 instances from
/// cross-contaminating each other's crash markers (debug builds use a
/// distinct bundle id).
enum ShutdownSentinel {
    enum PriorShutdown: Equatable {
        case clean(at: Date)
        case dirty(launchedAt: Date?)
        case missing
        case unreadable
        case invalid
    }

    private enum MarkerState {
        case missing
        case valid(Date)
        case unreadable
        case invalid
    }

    /// Default sentinel directory: `~/.c11/runtime/`. Created on first
    /// write; missing dir on recovery read = treat as crash.
    static func defaultDirectory(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        home
            .appendingPathComponent(".c11", isDirectory: true)
            .appendingPathComponent("runtime", isDirectory: true)
    }

    /// Opens the sentinel folder (`~/.c11/runtime`) by the store rule, with
    /// its parent (`~/.c11`) as the store root (C11-715): through the user's
    /// link only to a folder only they can write to, whose mode c11 leaves
    /// alone, and 0700 wherever c11 owns it. Markers are written and removed
    /// through the folder it returns, never by path (C11-716).
    @discardableResult
    static func prepareDirectory(_ directory: URL) throws -> PrivateFileWriter.StoreFolder {
        try PrivateFileWriter.storeFolderForWriting(directory, storeRoot: storeRoot(for: directory))
    }

    /// The sentinel folder for reading markers, by the same rule: nil when it
    /// does not exist, and a refusal when it is a folder c11 would not write to.
    static func openDirectoryForReading(_ directory: URL) throws -> PrivateFileWriter.StoreFolder? {
        try PrivateFileWriter.openStoreFolder(directory, storeRoot: storeRoot(for: directory), access: .read)
    }

    /// `~/.c11` for a `.c11/runtime` folder, so a link at `~/.c11` is judged;
    /// any other folder is its own store root, and nothing above it is
    /// treated as c11's.
    static func storeRoot(for directory: URL) -> URL {
        let parent = directory.deletingLastPathComponent()
        guard directory.lastPathComponent == "runtime",
              parent.lastPathComponent == C11Identity.runtimeDirectoryName else { return directory }
        return parent
    }

    /// Resolve the dirty sentinel URL for a given bundle id.
    static func dirtyURL(
        bundleId: String,
        directory: URL? = nil
    ) -> URL? {
        guard let dir = directory ?? defaultDirectory() else { return nil }
        let safe = sanitisedBundleId(bundleId)
        return dir.appendingPathComponent("shutdown.\(safe).dirty", isDirectory: false)
    }

    /// Resolve the clean sentinel URL for a given bundle id.
    static func cleanURL(
        bundleId: String,
        directory: URL? = nil
    ) -> URL? {
        guard let dir = directory ?? defaultDirectory() else { return nil }
        let safe = sanitisedBundleId(bundleId)
        return dir.appendingPathComponent("shutdown.\(safe).clean", isDirectory: false)
    }

    /// Inspect prior-shutdown state without mutating it. Caller is
    /// responsible for using the result before overwriting at this
    /// launch.
    static func readPriorShutdown(
        bundleId: String,
        directory: URL? = nil,
        fileManager: FileManager = .default,
        readData: ((URL) throws -> Data)? = nil
    ) -> PriorShutdown {
        guard let dir = directory ?? defaultDirectory(),
              let cleanURL = cleanURL(bundleId: bundleId, directory: dir),
              let dirtyURL = dirtyURL(bundleId: bundleId, directory: dir) else {
            return .missing
        }
        // Fails closed (a dirty restore) rather than trust a marker another
        // account could have put there (C11-715). Markers are read from the
        // folder checked (C11-716).
        let opened: PrivateFileWriter.StoreFolder?
        do { opened = try openDirectoryForReading(dir) } catch { return .unreadable }
        guard let folder = opened else { return .missing }
        let read = readData ?? { try folder.read(named: $0.lastPathComponent, maxBytes: 4096) }
        let clean = readMarker(cleanURL, in: folder, readData: read)
        let dirty = readMarker(dirtyURL, in: folder, readData: read)

        // A valid clean marker wins the intentional two-marker promotion
        // window. Invalid or unreadable clean data cannot mask dirty.
        if case .valid(let at) = clean { return .clean(at: at) }
        if case .valid(let at) = dirty { return .dirty(launchedAt: at) }
        if case .unreadable = clean { return .unreadable }
        if case .unreadable = dirty { return .unreadable }
        if case .invalid = clean { return .invalid }
        if case .invalid = dirty { return .invalid }
        return .missing
    }

    /// Only a valid readable clean marker authorizes clean restore. Explicit
    /// no-resume policy wins, and every uncertain state fails closed dirty.
    static func resolveRecoveryMode(
        explicitNoResume: Bool,
        priorShutdown: PriorShutdown
    ) -> ResumeRecoveryMode {
        if explicitNoResume { return .noResume }
        if case .clean = priorShutdown { return .clean }
        return .dirty
    }

    /// Write the dirty sentinel at app launch. Best-effort: a missing
    /// `~/.c11/runtime/` is created here. Errors are swallowed (returned
    /// boolean indicates success) — sentinel writes must NEVER block
    /// launch.
    @discardableResult
    static func writeDirty(
        bundleId: String,
        at: Date = Date(),
        directory: URL? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let dir = directory ?? defaultDirectory(),
              let url = dirtyURL(bundleId: bundleId, directory: dir) else {
            return false
        }
        do {
            let folder = try prepareDirectory(dir)
            // Remove any stale clean sentinel from a prior session so the
            // next-launch read distinguishes "this run is in flight" from
            // "this run terminated cleanly."
            if let cleanURL = cleanURL(bundleId: bundleId, directory: dir) {
                folder.remove(named: cleanURL.lastPathComponent)
            }
            let payload = "\(at.timeIntervalSince1970)\n"
            try folder.write(Data(payload.utf8), named: url.lastPathComponent)
            return true
        } catch {
            return false
        }
    }

    /// Promote dirty → clean. ONLY called after the forced final scrape
    /// AND the snapshot write have both succeeded. The two operations
    /// must complete before this is reached or the false-clean window
    /// the original design suffered from reappears.
    @discardableResult
    static func promoteToClean(
        bundleId: String,
        at: Date = Date(),
        directory: URL? = nil,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let dir = directory ?? defaultDirectory(),
              let cleanURL = cleanURL(bundleId: bundleId, directory: dir) else {
            return false
        }
        do {
            let folder = try prepareDirectory(dir)
            let payload = "\(at.timeIntervalSince1970)\n"
            try folder.write(Data(payload.utf8), named: cleanURL.lastPathComponent)
            // Remove the dirty marker last so a partially-completed
            // promote (interrupted between writeClean and removeDirty)
            // still classifies as a clean shutdown on next launch (the
            // read prefers `.clean` when present).
            if let dirtyURL = dirtyURL(bundleId: bundleId, directory: dir) {
                folder.remove(named: dirtyURL.lastPathComponent)
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: - Helpers

    static func sanitisedBundleId(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "unknown" }
        let component = trimmed.replacingOccurrences(
            of: "[^A-Za-z0-9._-]",
            with: "_",
            options: .regularExpression
        )
        // Preserve normal reverse-DNS dots while removing every path-
        // traversal-shaped run. The value is used as one filename component,
        // so no `..` sequence may survive sanitisation.
        return component.replacingOccurrences(
            of: "\\.{2,}",
            with: "_",
            options: .regularExpression
        )
    }

    private static func readMarker(
        _ url: URL,
        in folder: PrivateFileWriter.StoreFolder,
        readData: (URL) throws -> Data
    ) -> MarkerState {
        guard folder.contains(url.lastPathComponent) else { return .missing }
        let data: Data
        do {
            data = try readData(url)
        } catch {
            return .unreadable
        }
        guard let text = String(data: data, encoding: .utf8) else { return .invalid }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let interval = TimeInterval(trimmed), interval.isFinite else { return .invalid }
        return .valid(Date(timeIntervalSince1970: interval))
    }
}

/// C11H-100: TERM is a clean quit. The installer's update (`scripts/c11-install.sh`), `kill <pid>`
/// and launchd at shutdown end c11 with TERM, whose default action ends the process before the
/// final snapshot and the clean marker above, so every update read as a crash. Once the startup
/// restore is ready, the app installs this source, and the first TERM runs the quit File > Quit
/// runs, minus its confirmation sheet: conversations suspend, the final snapshot is written and
/// the marker is promoted to clean. Before then TERM keeps its default action, so a final snapshot
/// can never replace the saved session with a half-restored one. A wedged main thread never runs
/// the handler; the sender's bounded wait and KILL end it, and that launch reads dirty, as it should.
final class TerminationSignalQuit {
    private var quitting = false
    private var source: DispatchSourceSignal?

    /// One TERM: the first runs `cleanQuit`; later ones, while that quit runs, do nothing.
    @discardableResult
    func received(cleanQuit: () -> Void) -> Bool {
        guard !quitting else { return false }
        quitting = true
        cleanQuit()
        return true
    }

    /// Route TERM to `handler` on `queue` instead of its default action. Idempotent.
    func install(queue: DispatchQueue = .main, handler: @escaping () -> Void) {
        guard source == nil else { return }
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        source.setEventHandler(handler: handler)
        source.resume()
        // The source sees TERM through kqueue; ignoring the default action keeps the process
        // alive for it. Set after resume, so no TERM lands between the two unseen.
        signal(SIGTERM, SIG_IGN)
        self.source = source
    }
}
