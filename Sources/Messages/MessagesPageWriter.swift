import Foundation
import OSLog

/// Keeps the local messages page current without making the event-emitting or
/// UI paths wait on page rendering. All source reads, JSON encoding, and file
/// replacement happen on this utility queue.
final class MessagesPageWriter {
    static let shared = MessagesPageWriter()
    static let pageDidWriteNotification = Notification.Name("com.stage11.c11.messages-page-did-write")

    private let queue: DispatchQueue
    private let lock = NSLock()
    private let fixedStateURL: URL?
    /// The session snapshot the page reads panel names from. Nil with a fixed
    /// state URL (tests) unless one is passed, so tests never read the
    /// operator's live session.
    private let fixedSessionURL: URL?
    private var sessionURL: URL?
    /// Where the page goes when no path to `<state>/messages` is safe to load
    /// it by (C11-729). With a fixed state URL (tests) only the one passed.
    private let fallbackDirectoryURL: URL?
    /// This build's page file name.
    private let pageName = MessagesPageLayout.pageFileName(bundleIdentifier: Bundle.main.bundleIdentifier)
    /// Where this run wrote the page, or found it after its checks: the one
    /// place a browser loads it from (C11-729). Under `lock`.
    private var keptPageURL: URL?
    /// The folders this build's page is or was kept in, by path: `<state>/
    /// messages` as c11 names it and with every link resolved, and the
    /// per-user fallback's. A load of the page from any of them goes to
    /// `keptPageURL`. Under `lock`.
    private var pagePlaces: Set<String> = []
    /// Page loads asked for before `start()`. Under `lock`.
    private var loadsBeforeStart: [() -> Void] = []
    /// This writer will never write a page: an XCTest host's shared writer,
    /// or one whose state folder could not be found. A load by the page's
    /// name is then an ordinary load. Under `lock` once set.
    private var neverWrites: Bool
    private let debounceInterval: TimeInterval
    private let maxWaitInterval: TimeInterval
    private let observeEvents: Bool
    private let allowStartUnderXCTest: Bool
    private var stateURL: URL?
    /// Where the mailbox tree is: the state root for the release app, a debug
    /// or tagged build's own folder (`MailboxStateRoot`, C11H-439).
    private var mailboxStateURL: URL?
    /// Queue-confined: someone has looked at the page in this run. Until then
    /// the writer does not rebuild, so launch never reads the mailbox tree.
    private var viewed = false
    /// A look that came before `start()` (a restored browser panel).
    private var viewerPending = false
    private var eventObserver: NSObjectProtocol?
    private var started = false
    private var generation: UInt64 = 0
    private var pendingSince: DispatchTime?
    /// Queue-confined cache of parsed event-log files. Startup fills it from
    /// the full current + rolled log set; debounced live writes only reread
    /// files whose size or modification date changed.
    private var eventLogCache = MessagesPageEventLogCache()
    /// Queue-confined durable mailbox snapshot. Plain `c11 send` events do
    /// not touch envelope files, and mailbox event payloads carry the body
    /// needed by the live page, so both channels can reuse this snapshot.
    /// The first rebuild after someone looks performs the full scan so older
    /// bodies survive event-log rotation via `_read/`, inbox, and `_rejected/`.
    private var mailboxArtifactsCache: [MessagesPageMailboxArtifact]?
    private var mailboxRefreshRequested = true
    /// Queue-confined: the last decoded panel directory and the session file
    /// state it came from, so an unchanged session is not decoded again.
    private var directoryCache: (key: String, directory: MessagesPageDirectory)?
    /// Queue-confined: live panel facts from the operator's last request,
    /// applied until the session file is written after they were captured.
    private var liveOverlay: (capturedAt: Date, panels: [MessagesPageDirectory.Panel])?

    init(
        stateURL: URL? = nil,
        sessionURL: URL? = nil,
        fallbackDirectoryURL: URL? = nil,
        debounceInterval: TimeInterval = 1.0,
        maxWaitInterval: TimeInterval = 5.0,
        observeEvents: Bool = true,
        allowStartUnderXCTest: Bool = false,
        label: String = "com.stage11.c11.messages-page-writer"
    ) {
        self.fixedStateURL = stateURL
        self.fixedSessionURL = sessionURL
        self.fallbackDirectoryURL = fallbackDirectoryURL
            ?? (stateURL == nil ? MessagesPageLayout.defaultFallbackDirectoryURL() : nil)
        self.debounceInterval = max(0, debounceInterval)
        self.maxWaitInterval = max(self.debounceInterval, maxWaitInterval)
        self.observeEvents = observeEvents
        self.allowStartUnderXCTest = allowStartUnderXCTest
        self.neverWrites = !allowStartUnderXCTest && Self.isRunningUnderXCTest()
        self.queue = DispatchQueue(label: label, qos: .utility)
    }

    deinit {
        if let eventObserver {
            NotificationCenter.default.removeObserver(eventObserver)
        }
    }

    func start() {
        guard allowStartUnderXCTest || !Self.isRunningUnderXCTest() else { return }
        lock.lock()
        guard !started else {
            lock.unlock()
            return
        }
        guard let resolvedStateURL = fixedStateURL ?? (try? EventLogLayout.defaultStateURL()) else {
            neverWrites = true
            let waitingLoads = loadsBeforeStart
            loadsBeforeStart = []
            lock.unlock()
            waitingLoads.forEach { $0() }
            return
        }
        stateURL = resolvedStateURL
        pagePlaces.insert(Self.place(MessagesPageLayout.directoryURL(state: resolvedStateURL)))
        if let fallbackDirectoryURL { pagePlaces.insert(Self.place(fallbackDirectoryURL)) }
        mailboxStateURL = fixedStateURL ?? (try? MailboxLayout.defaultStateURL()) ?? resolvedStateURL
        sessionURL = fixedSessionURL
            ?? (fixedStateURL == nil ? SessionPersistenceStore.defaultSnapshotFileURL() : nil)
        started = true
        mailboxRefreshRequested = true
        if observeEvents {
            eventObserver = NotificationCenter.default.addObserver(
                forName: EventLog.eventWrittenNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                guard let type = notification.object as? String,
                      MessagesPageWriter.isMessageEvent(type) else { return }
                self?.scheduleRebuild(refreshMailbox: false)
            }
        }
        let lookedAlready = viewerPending
        viewerPending = false
        let waitingLoads = loadsBeforeStart
        loadsBeforeStart = []
        lock.unlock()
        waitingLoads.forEach { $0() }

        // C11H-439: no rebuild at launch. The page the last run wrote stays
        // until someone looks; the first look rebuilds it, reading every
        // workspace's mailbox tree once, and message events keep it current
        // from then on. Launch never walks the workspaces folder.
        if lookedAlready { noteViewer() }
    }

    /// Someone is looking at the page (a browser panel showing it, the
    /// conversation web). The first look in a run rebuilds it with the full
    /// mailbox scan; the panel reloads when the page is written.
    func noteViewer() {
        lock.lock()
        guard started, let resolvedStateURL = stateURL else {
            viewerPending = true
            lock.unlock()
            return
        }
        lock.unlock()
        queue.async { [weak self] in
            guard let self, !self.viewed else { return }
            self.viewed = true
            do {
                try self.rebuild(stateURL: resolvedStateURL, forceMailboxRefresh: false)
            } catch {
                Self.logRebuildFailure(error: error, stateURL: resolvedStateURL, phase: "first_look")
            }
        }
    }

    /// Test-only lifecycle seam. Production callers use `start()` and never
    /// need to stop the process-wide writer.
    func stopForTesting() {
        lock.lock()
        let observer = eventObserver
        eventObserver = nil
        started = false
        generation &+= 1
        pendingSince = nil
        eventLogCache = MessagesPageEventLogCache()
        mailboxArtifactsCache = nil
        directoryCache = nil
        liveOverlay = nil
        viewerPending = false
        keptPageURL = nil
        pagePlaces = []
        loadsBeforeStart = []
        lock.unlock()
        queue.sync { viewed = false }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Synchronously rebuild a page in the resolved state directory. Callers
    /// use this only from tests or a non-UI maintenance path. UI callers must
    /// use `ensurePage(onReady:)` so a missing page never blocks the main
    /// thread behind the writer queue.
    func rebuildNow() throws {
        lock.lock()
        let resolvedStateURL = stateURL ?? fixedStateURL
        lock.unlock()
        guard let resolvedStateURL else {
            throw EventLogLayout.Error.stateDirectoryUnavailable
        }
        try queue.sync {
            viewed = true
            try rebuild(stateURL: resolvedStateURL, forceMailboxRefresh: true)
        }
    }

    /// Test-only spelling retained so logic tests make the filesystem seam
    /// explicit at the call site.
    func rebuildNowForTesting() throws {
        try rebuildNow()
    }

    /// Test seam: returns after everything queued on the writer so far.
    func syncForTesting() {
        queue.sync {}
    }

    /// Test-only trigger for exercising debounce/max-wait behavior without
    /// manufacturing an EventLog notification or touching process-wide state.
    func scheduleRebuildForTesting(refreshMailbox: Bool = false) {
        scheduleRebuild(refreshMailbox: refreshMailbox)
    }

    /// Resolve a page for a view request without waiting on the writer from the
    /// caller's thread. If the page is missing, the rebuild and callback stay
    /// on the utility queue; callers can hop to the main actor only when the
    /// file is ready to be opened.
    func ensurePage(onReady: @escaping (Result<URL, Swift.Error>) -> Void) {
        lock.lock()
        let resolvedStateURL = stateURL ?? fixedStateURL
        let isStarted = started
        lock.unlock()

        guard isStarted, let resolvedStateURL else {
            onReady(.failure(EventLogLayout.Error.stateDirectoryUnavailable))
            return
        }
        if let pageURL = keptPage() {
            onReady(.success(pageURL))
            noteViewer()
            return
        }

        queue.async { [weak self] in
            guard let self else { return }
            let firstLook = !self.viewed
            self.viewed = true
            do {
                if let found = self.existingPageURL(stateURL: resolvedStateURL) {
                    onReady(.success(found))
                    // The first look in a run refreshes the page an earlier
                    // run wrote, as `noteViewer` would; a panel on it reloads.
                    if firstLook {
                        do {
                            try self.rebuild(stateURL: resolvedStateURL, forceMailboxRefresh: false)
                        } catch {
                            Self.logRebuildFailure(error: error, stateURL: resolvedStateURL, phase: "first_look")
                        }
                    }
                    return
                }
                onReady(.success(try self.rebuild(stateURL: resolvedStateURL, forceMailboxRefresh: true)))
            } catch {
                Self.logRebuildFailure(error: error, stateURL: resolvedStateURL, phase: "ensure")
                onReady(.failure(error))
            }
        }
    }

    /// Rebuild now on the writer queue, then hand back the page. For an
    /// operator opening the conversation web: the page names panels as of
    /// this moment, not as of the last message. Falls back to the existing
    /// page if the rebuild fails.
    func ensureFreshPage(
        livePanels: [MessagesPageDirectory.Panel]? = nil,
        onReady: @escaping (Result<URL, Swift.Error>) -> Void
    ) {
        lock.lock()
        let resolvedStateURL = stateURL ?? fixedStateURL
        let isStarted = started
        lock.unlock()
        guard isStarted, let resolvedStateURL else {
            onReady(.failure(EventLogLayout.Error.stateDirectoryUnavailable))
            return
        }
        let capturedAt = Date()
        queue.async { [weak self] in
            guard let self else { return }
            if let livePanels { self.liveOverlay = (capturedAt, livePanels) }
            self.viewed = true
            do {
                onReady(.success(try self.rebuild(stateURL: resolvedStateURL, forceMailboxRefresh: false)))
            } catch {
                Self.logRebuildFailure(error: error, stateURL: resolvedStateURL, phase: "fresh")
                onReady(self.existingPageURL(stateURL: resolvedStateURL).map { .success($0) } ?? .failure(error))
            }
        }
    }

    private func scheduleRebuild(refreshMailbox: Bool) {
        let now = DispatchTime.now()
        lock.lock()
        guard started else {
            lock.unlock()
            return
        }
        if refreshMailbox {
            mailboxRefreshRequested = true
        }
        let shouldScheduleMaxWait = pendingSince == nil
        if pendingSince == nil {
            pendingSince = now
        }
        generation &+= 1
        let scheduledGeneration = generation
        let debounceDeadline = now.uptimeNanoseconds
            + UInt64(debounceInterval * 1_000_000_000)
        let maxDeadline = pendingSince!.uptimeNanoseconds
            + UInt64(maxWaitInterval * 1_000_000_000)
        let deadline = DispatchTime(uptimeNanoseconds: min(debounceDeadline, maxDeadline))
        lock.unlock()

        if shouldScheduleMaxWait {
            queue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: maxDeadline)) { [weak self] in
                self?.runMaxWaitIfDue()
            }
        }

        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let shouldRun = self.started && self.generation == scheduledGeneration
            if shouldRun {
                self.pendingSince = nil
            }
            self.lock.unlock()
            guard shouldRun else { return }
            self.rebuildQuietly()
        }
    }

    /// The max-wait item is deliberately independent of `generation`. New
    /// events cancel trailing debounce generations, but they must not postpone
    /// the first rebuild past the pending batch's deadline.
    private func runMaxWaitIfDue() {
        lock.lock()
        guard started, let pendingSince else {
            lock.unlock()
            return
        }
        let deadline = pendingSince.uptimeNanoseconds
            + UInt64(maxWaitInterval * 1_000_000_000)
        let now = DispatchTime.now().uptimeNanoseconds
        if now < deadline {
            lock.unlock()
            return
        }
        generation &+= 1
        self.pendingSince = nil
        lock.unlock()
        rebuildQuietly()
    }

    private func rebuildQuietly() {
        lock.lock()
        let resolvedStateURL = stateURL
        let isStarted = started
        lock.unlock()
        guard isStarted, viewed, let resolvedStateURL else { return }
        do {
            try rebuild(stateURL: resolvedStateURL, forceMailboxRefresh: false)
        } catch {
            Self.logRebuildFailure(error: error, stateURL: resolvedStateURL, phase: "debounced")
        }
    }

    @discardableResult
    private func rebuild(stateURL: URL, forceMailboxRefresh: Bool) throws -> URL {
        lock.lock()
        let refreshMailbox = forceMailboxRefresh || mailboxRefreshRequested || mailboxArtifactsCache == nil
        mailboxRefreshRequested = false
        let resolvedSessionURL = sessionURL ?? fixedSessionURL
        let resolvedMailboxStateURL = mailboxStateURL ?? stateURL
        lock.unlock()

        let source = MessagesPageSource.load(
            stateURL: stateURL,
            eventLogCache: &eventLogCache,
            mailboxArtifacts: refreshMailbox ? nil : mailboxArtifactsCache,
            mailboxStateURL: resolvedMailboxStateURL
        )
        mailboxArtifactsCache = source.mailboxArtifacts
        var snapshot = MessagesPageBuilder.build(
            events: source.events,
            mailboxArtifacts: source.mailboxArtifacts
        )
        var directory = cachedDirectory(sessionURL: resolvedSessionURL)
        if let overlay = liveOverlay {
            if sessionModifiedAt(resolvedSessionURL).map({ $0 > overlay.capturedAt }) == true {
                liveOverlay = nil
            } else {
                directory = directory.overlaying(live: overlay.panels)
            }
        }
        directory = directory.adding(history: MessagesPagePanelHistory.build(events: source.events))
        snapshot.directory = directory.relevant(to: snapshot.messages)
        let html = MessagesPageRenderer.render(snapshot: snapshot)
        return try writeAtomically(html: html, stateURL: stateURL)
    }

    private func sessionModifiedAt(_ sessionURL: URL?) -> Date? {
        guard let sessionURL else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: sessionURL.path))?[.modificationDate] as? Date
    }

    private func cachedDirectory(sessionURL: URL?) -> MessagesPageDirectory {
        guard let sessionURL else { return .empty }
        // File attributes, not URL resource values: Foundation caches those on
        // the URL and clears them per run-loop pass, and this queue has none.
        let attributes = try? FileManager.default.attributesOfItem(atPath: sessionURL.path)
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? -1
        let key = "\(sessionURL.path)|\(modified)|\(size)"
        if let directoryCache, directoryCache.key == key { return directoryCache.directory }
        let directory = MessagesPageDirectory.load(sessionURL: sessionURL)
        directoryCache = (key, directory)
        return directory
    }

    /// Writes the page where `pageFolder` keeps it and returns the URL it is
    /// loaded by. The page is 0600 and replaced by a rename in the folder
    /// checked, never written through a link (C11-716).
    private func writeAtomically(html: String, stateURL: URL) throws -> URL {
        let name = pageName
        let found: (folder: PrivateFileWriter.StoreFolder, url: URL)?
        do {
            found = try pageFolder(stateURL: stateURL, access: .write)
        } catch {
            forgetKeptPage()
            throw error
        }
        guard let kept = found else {
            forgetKeptPage()
            throw PrivateFileWriter.DirectoryError.unsafeDirectory(MessagesPageLayout.directoryURL(state: stateURL).path)
        }
        try kept.folder.write(Data(html.utf8), named: name)
        let pageURL = kept.url.appendingPathComponent(name, isDirectory: false)
        lock.lock()
        keptPageURL = pageURL
        lock.unlock()
        NotificationCenter.default.post(
            name: Self.pageDidWriteNotification,
            object: pageURL
        )
        return pageURL
    }

    /// The page this run wrote or found, when it is still there; nil until
    /// then. Reads no folder, so a view request on the main thread may ask.
    func keptPage() -> URL? {
        lock.lock()
        let kept = started ? keptPageURL : nil
        lock.unlock()
        guard let kept, FileManager.default.fileExists(atPath: kept.path) else { return nil }
        return kept
    }

    /// The page as it is on disk now, after the checks a write makes; nil
    /// before the writer starts or when there is no page where it is kept.
    /// Makes nothing, but walks the folders: not for the main thread. Never
    /// the page at c11's default path without its check: a browser loads
    /// the page by path (C11-729).
    func existingPageURL() -> URL? {
        lock.lock()
        let resolvedStateURL = stateURL ?? fixedStateURL
        let isStarted = started
        lock.unlock()
        guard isStarted, let resolvedStateURL else { return nil }
        return existingPageURL(stateURL: resolvedStateURL)
    }

    private func existingPageURL(stateURL: URL) -> URL? {
        guard let kept = try? pageFolder(stateURL: stateURL, access: .read),
              kept.folder.holdsPrivateFile(named: pageName) else {
            forgetKeptPage()
            return nil
        }
        let pageURL = kept.url.appendingPathComponent(pageName, isDirectory: false)
        lock.lock()
        keptPageURL = pageURL
        lock.unlock()
        return pageURL
    }

    private func forgetKeptPage() {
        lock.lock()
        keptPageURL = nil
        lock.unlock()
    }

    /// What a browser does with `url` (C11-729). This build's page loads only
    /// from where the writer keeps it: a load of it from any place it is or
    /// was kept (a panel restored from an earlier run, a hibernated panel
    /// waking, the default path an older c11 saved) goes there instead,
    /// keeping its view and scope. Until the writer has written or found the
    /// page, a load of a file by the page's name in a `messages` folder
    /// waits. Any other file is an ordinary load. Reads no folder.
    enum PageLoad: Equatable {
        case ordinary
        case load(URL)
        case wait
    }

    func pageLoad(for url: URL) -> PageLoad {
        guard url.isFileURL, MessagesPageLayout.isMessagesPageURL(url), url.lastPathComponent == pageName else {
            return .ordinary
        }
        lock.lock()
        defer { lock.unlock() }
        if neverWrites { return .ordinary }
        guard started, let kept = keptPageURL else { return .wait }
        guard pagePlaces.contains(Self.place(url.deletingLastPathComponent())) else { return .ordinary }
        if PrivateFileWriter.lexical(url).path == PrivateFileWriter.lexical(kept).path { return .load(url) }
        return .load(MessagesPageLayout.page(kept, keepingFragmentOf: url))
    }

    /// Calls `onTarget`, on any thread, with where a browser loads
    /// `url` once the writer knows (`pageLoad`): the kept page, written or
    /// found first, or `url` itself when it is not the page after all. When
    /// the page has nowhere safe to be kept, a load from any of its places,
    /// links resolved, is dropped.
    func whenPageReady(for url: URL, onTarget: @escaping (URL) -> Void) {
        lock.lock()
        if neverWrites {
            lock.unlock()
            onTarget(url)
            return
        }
        guard started else {
            loadsBeforeStart.append { [weak self] in self?.whenPageReady(for: url, onTarget: onTarget) }
            lock.unlock()
            return
        }
        lock.unlock()
        ensurePage { [weak self] result in
            guard let self else { return }
            switch self.pageLoad(for: url) {
            case .ordinary: onTarget(url)
            case let .load(target): onTarget(target)
            case .wait:
                if case .failure = result, !self.isPagePlace(url.deletingLastPathComponent()) { onTarget(url) }
            }
        }
    }

    /// `folder` is, or resolves to, a place the page is or was kept.
    private func isPagePlace(_ folder: URL) -> Bool {
        lock.lock()
        let places = pagePlaces
        lock.unlock()
        if places.contains(Self.place(folder)) { return true }
        let resolved = folder.resolvingSymlinksInPath().path
        return places.contains { URL(fileURLWithPath: $0, isDirectory: true).resolvingSymlinksInPath().path == resolved }
    }

    /// A folder as the page's places name it: its path, lexically, with the
    /// system's own `/private` link above `/var` and `/tmp` taken off, so the
    /// per-user folder matches by either name.
    private static func place(_ folder: URL) -> String {
        let path = PrivateFileWriter.lexical(folder).path
        for system in ["/private/var/", "/private/tmp/"] where path.hasPrefix(system) {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    /// The folder the page is kept in, held open, and the URL of that folder
    /// with every link resolved, which the page is loaded by (C11-729). A
    /// browser loads the page by that path long after it is written, so the
    /// page gets the launch-prompt rule (C11-716): `<state>/messages` when no
    /// other account can change what its path leads to; otherwise, on a
    /// volume that keeps no owners or under a folder another account can
    /// change, `fallbackDirectoryURL`, in c11's own per-user folder. A folder
    /// the store walk refuses (C11-715) is refused, not moved. Nil for a
    /// lookup that finds no folder.
    private func pageFolder(
        stateURL: URL,
        access: PrivateFileWriter.StoreAccess
    ) throws -> (folder: PrivateFileWriter.StoreFolder, url: URL)? {
        // The store rule (C11-715): 0700 when it is c11's folder; through the
        // user's link only to a folder only they can write to, whose mode c11
        // leaves alone.
        let directory = MessagesPageLayout.directoryURL(state: stateURL)
        guard let folder = try PrivateFileWriter.openStoreFolder(directory, storeRoot: directory, access: access) else {
            return nil
        }
        // Where the folder is, links resolved, is one of the page's places
        // whether or not the page may stay there.
        notePlace(PrivateFileWriter.currentPath(of: folder.descriptor))
        if let path = folder.pathNoOtherAccountCanChange() {
            return (folder, URL(fileURLWithPath: path, isDirectory: true))
        }
        guard let fallback = fallbackDirectoryURL,
              let kept = try PrivateFileWriter.openStoreFolder(
                fallback, storeRoot: fallback.deletingLastPathComponent(), access: access) else {
            return nil
        }
        guard let path = kept.pathNoOtherAccountCanChange() else {
            throw PrivateFileWriter.DirectoryError.unsafeDirectory(fallback.path)
        }
        notePlace(path)
        return (kept, URL(fileURLWithPath: path, isDirectory: true))
    }

    private func notePlace(_ path: String?) {
        guard let path else { return }
        lock.lock()
        pagePlaces.insert(Self.place(URL(fileURLWithPath: path, isDirectory: true)))
        lock.unlock()
    }

    private static let logger = Logger(
        subsystem: "com.stage11.c11",
        category: "messages-page"
    )

    private static func logRebuildFailure(error: Swift.Error, stateURL: URL, phase: String) {
        logger.error(
            "messages_page_rebuild_failed phase=\(phase, privacy: .public) state=\(stateURL.path, privacy: .private(mask: .hash)) error=\(String(describing: error), privacy: .public)"
        )
    }

    static func isRunningUnderXCTest(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        MailboxStateRoot.isRunningUnderXCTest(environment)
    }

    private static func isMessageEvent(_ type: String) -> Bool {
        EventEnvelope.canonicalType(type) == EventEnvelope.EventType.panelInputSent.rawValue
            || type.hasPrefix("mailbox.")
    }
}
