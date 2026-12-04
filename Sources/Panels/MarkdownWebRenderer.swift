import AppKit
import Combine
import Bonsplit
import WebKit

@MainActor
final class MarkdownSchemeHandler: NSObject, WKURLSchemeHandler {
    private var policy: MarkdownAssetPolicy
    private var active: [ObjectIdentifier: UUID] = [:]
    private let queue = DispatchQueue(label: "com.stage11.c11.markdown-assets", qos: .userInitiated)

    init(policy: MarkdownAssetPolicy) { self.policy = policy }

    /// Points relative-image serving at the document now shown (C11-387). In-flight
    /// requests keep the policy they started with.
    func retargetDocument(to directory: URL?) {
        policy = policy.retargeted(documentDirectory: directory)
    }

    /// The folder relative images are read from now, if any.
    var documentImageRoot: URL? { policy.document?.directory }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        let token = UUID()
        active[key] = token
        let policy = self.policy
        let url = urlSchemeTask.request.url
        queue.async { [weak self] in
            let result = Result { () throws -> (Data, String) in
                guard let url else { throw URLError(.badURL) }
                let resource = try policy.resource(for: url)
                return (resource.data, resource.mime)
            }
            DispatchQueue.main.async {
                guard let self, self.active[key] == token else { return }
                self.active.removeValue(forKey: key)
                switch result {
                case .success(let (data, mime)):
                    guard let url else { return }
                    let headers = ["Content-Type": mime + (mime.hasPrefix("text/") ? "; charset=utf-8" : ""),
                                   "Content-Security-Policy": MarkdownAssetPolicy.csp,
                                   "X-Content-Type-Options": "nosniff"]
                    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)
                        ?? URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
                    urlSchemeTask.didReceive(response)
                    urlSchemeTask.didReceive(data)
                    urlSchemeTask.didFinish()
                case .failure(let error): urlSchemeTask.didFailWithError(error)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        active.removeValue(forKey: ObjectIdentifier(urlSchemeTask))
    }
}

/// Read-only content must not claim WebKit's page zoom shortcuts.
final class MarkdownWKWebView: WKWebView {
    var panelLinkActivation: PanelLinkActivation?
    var allowsPanelFocus = false
    var schemeHandler: MarkdownSchemeHandler?
    weak var renderer: MarkdownWebRenderer?
    /// C11-719: the file is a linked machine's show; nothing in it leaves the fence.
    var showsLinkedMachine = false
    var onShowPanelDetails: (() -> Void)?
    var onViewportSizeChange: ((NSSize) -> Void)?
    /// SwiftUI hosts that may show this web view; see `MarkdownWebViewContainer`.
    let hostContainers = NSHashTable<MarkdownWebViewContainer>.weakObjects()
    private var pointerFocus = false
    private var retainedViewport: NSSize?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        renderer?.synchronize()
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        pruneContextMenu(menu)

        guard !menu.items.contains(where: { $0.action == #selector(showPanelDetails(_:)) }) else { return }
        if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }
        let details = NSMenuItem(
            title: String(localized: "surfaceManifest.menuItem", defaultValue: "Panel Details"),
            action: #selector(showPanelDetails(_:)),
            keyEquivalent: ""
        )
        details.target = self
        menu.addItem(details)
    }

    /// Drops what the reader never offers, and for a linked machine's show
    /// every item that hands a link or the selection to another app.
    func pruneContextMenu(_ menu: NSMenu) {
        // Services ("Open URL", "New Email With Selection") hand the selection to other apps.
        if showsLinkedMachine { menu.allowsContextMenuPlugIns = false }
        for item in Array(menu.items.reversed())
        where Self.isBlockedContextMenuItem(item) || (showsLinkedMachine && ShowFence.handsOut(item)) {
            menu.removeItem(item)
        }
    }

    private static func isBlockedContextMenuItem(_ item: NSMenuItem) -> Bool {
        let identifier = item.identifier?.rawValue ?? ""
        let title = item.title.lowercased()
        return identifier.hasPrefix("WKMenuItemIdentifier") && (
            identifier.contains("Open") || identifier.contains("Back") || identifier.contains("Forward") ||
                identifier.contains("Download") ||
                identifier.contains("Reload") || identifier.localizedCaseInsensitiveContains("CopyLink")
        ) || title.hasPrefix("open ") || title == "back" || title == "forward" ||
            title.contains("download") || title.contains("reload") || title == "copy link"
    }

    @objc private func showPanelDetails(_ sender: Any?) {
        _ = sender
        onShowPanelDetails?()
    }

    /// SwiftUI zeroes a dismantled host. Keep a hidden reader at its last
    /// mounted size so later visible() capture uses the operator's geometry.
    func setViewportVisible(_ visible: Bool) {
        if visible { retainedViewport = nil }
        else if frame.width > 0, frame.height > 0 { retainedViewport = frame.size }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let size = retainedViewport ?? newSize
        super.setFrameSize(size)
        if retainedViewport == nil { onViewportSizeChange?(size) }
    }

    override var frame: NSRect {
        get { super.frame }
        set {
            var rect = newValue
            if let retainedViewport { rect.size = retainedViewport }
            super.frame = rect
            if retainedViewport == nil { onViewportSizeChange?(rect.size) }
        }
    }

    override func becomeFirstResponder() -> Bool {
        guard allowsPanelFocus || pointerFocus else { return false }
        return super.becomeFirstResponder()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        requestPanelFocusIfAllowed()
    }

    func requestPanelFocusIfAllowed() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.allowsPanelFocus else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    override func mouseDown(with event: NSEvent) {
        panelLinkActivation?.invalidate()
        pointerFocus = true
        defer { pointerFocus = false }
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        panelLinkActivation?.record(event)
        super.mouseUp(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 36 || event.keyCode == 76 { return false }
        guard shouldRouteCommandEquivalentDirectlyToMainMenu(event) else {
            return super.performKeyEquivalent(with: event)
        }
        if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return true }
        if AppDelegate.shared?.handleWebPanelKeyEquivalent(event) == true { return true }
        if ["=", "+", "-", "0"].contains(event.charactersIgnoringModifiers ?? "") {
            return false // Never let WebKit page zoom claim c11's scale shortcuts.
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        panelLinkActivation?.record(event)
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command),
           AppDelegate.shared?.handleWebPanelKeyEquivalent(event) == true { return }
        super.keyDown(with: event)
    }

    override func registerForDraggedTypes(_ newTypes: [NSPasteboard.PasteboardType]) {
        let filtered = DragOverlayRoutingPolicy.webViewDragTypes(newTypes)
        if !filtered.isEmpty { super.registerForDraggedTypes(filtered) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { false }
}

struct MarkdownReaderReadout: Equatable {
    var headingPath: [String] = []
    var progress = 0.0
    var minutesLeft = 0
    var mode = "read"
}

struct MarkdownReaderFindSnapshot: Equatable {
    let isOpen: Bool
    let query: String
    let matches: Int
    let current: Int
}

struct MarkdownReaderThemeChoice: Equatable, Identifiable {
    let id: String
    let label: String
    let scheme: String
    let defaultTypeface: String
}

struct MarkdownReaderTypefaceChoice: Equatable, Identifiable {
    let id: String
    let label: String
    let family: String
    let measure: Double?
    let leading: Double?
}

struct MarkdownReaderOutlineSnapshot: Equatable {
    var revision = ""
    var isOpen = false
    var isDocked = false
    var choice: Bool? = nil
}

@MainActor
final class MarkdownReaderReadoutState: ObservableObject {
    @Published private(set) var value = MarkdownReaderReadout()
    func update(_ value: MarkdownReaderReadout) { if self.value != value { self.value = value } }
}

@MainActor
final class MarkdownReaderFindState: ObservableObject {
    @Published private(set) var value: MarkdownReaderFindSnapshot?
    func update(_ value: MarkdownReaderFindSnapshot?) { if self.value != value { self.value = value } }
}

@MainActor
final class MarkdownReaderOutlineState: ObservableObject {
    @Published private(set) var value = MarkdownReaderOutlineSnapshot()
    func update(_ value: MarkdownReaderOutlineSnapshot) { if self.value != value { self.value = value } }

    func update(from state: [String: Any]) {
        let outline = state["outline"] as? [String: Any] ?? [:]
        let revision = state["revision"].map { String(describing: $0) } ?? ""
        update(MarkdownReaderOutlineSnapshot(
            revision: revision,
            isOpen: outline["open"] as? Bool ?? false,
            isDocked: outline["docked"] as? Bool ?? false,
            choice: outline["choice"] as? Bool
        ))
    }
}

@MainActor
final class MarkdownWebRenderer: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    /// Shared process resources, separate controllers/handlers per document.
    private static let processPool = WKProcessPool()
    private static let dataStore = WKWebsiteDataStore.nonPersistent()
    private(set) var webView: MarkdownWKWebView
    /// Bumps when the web view is replaced so SwiftUI mounts the new one.
    @Published private(set) var webViewGeneration = 0
    private(set) var state: [String: Any] = [:]
    @Published private(set) var themeChoices: [MarkdownReaderThemeChoice] = []
    @Published private(set) var typefaceChoices: [MarkdownReaderTypefaceChoice] = []
    let readerReadout = MarkdownReaderReadoutState()
    let readerFind = MarkdownReaderFindState()
    let readerOutline = MarkdownReaderOutlineState()
    @Published private(set) var failure: Bool = false {
        didSet {
            if failure {
                resolveRenderWaiters(success: false)
                MarkdownRendererCache.shared.reconsider()
            }
        }
    }
    @Published private(set) var renderedRevision: Int?
    private weak var panel: MarkdownPanel?
    private var stateObservers: [UUID: ([String: Any]?) -> Void] = [:]
    private var renderWaiters: [UUID: (Bool) -> Void] = [:]
    private var ready = false
    private var entryNavigationAdmitted = false
    private var closed = false
    private var loadedContent: String?
    private var loadedDocumentPath: String?
    private var loadedSettings: [String: String] = [:]
    private var revision = 0
    private var pendingRestorePosition: MarkdownReadingPosition?
    private var lastCorpusPublishedKey: String?
    private var pendingNavigationFragment: String?
    private var hasPendingNavigation = false
    private var pendingNavigationToken = 0
    private(set) var navigationToken = 0
    private var activePeekRequestID: Int?
    /// The link preview a hover asked for and the renderer is preparing, if any.
    var pendingPeekRequestID: Int? { activePeekRequestID }
    private var restoreContentBeforeReload: String?
    private var activeQueries = 0
    private let startedAt = ProcessInfo.processInfo.systemUptime
    var hasQueriesInFlight: Bool { activeQueries > 0 }
    var canCaptureReadingPosition: Bool { ready || failure }
    var isReadyForQueries: Bool { ready && !closed }
    private var recovery = MarkdownRendererRecovery()

    init(panel: MarkdownPanel) {
        self.panel = panel
        navigationToken = panel.currentNavigationToken
        let pendingNavigation = panel.takePendingNavigation()
        pendingRestorePosition = pendingNavigation.position ?? panel.readingPosition
        pendingNavigationFragment = pendingNavigation.fragment
        hasPendingNavigation = pendingNavigation.position != nil || pendingNavigation.fragment != nil
        pendingNavigationToken = navigationToken
        restoreContentBeforeReload = panel.readingContent
        webView = Self.makeWebView(panel: panel)
        super.init()
        adopt(webView)
        webView.load(URLRequest(url: MarkdownAssetPolicy.entryURL))
    }

    func close() {
        guard !closed else { return }
        closed = true
        resolveRenderWaiters(success: false)
        let observers = Array(stateObservers.values)
        stateObservers.removeAll()
        observers.forEach { $0(nil) }
        webView.stopLoading()
        webView.renderer = nil
        webView.onShowPanelDetails = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "c11md")
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    /// State observers do not retain a hidden reader. The panel-level watch
    /// subscription survives cache eviction and attaches to a later renderer.
    func observeState(_ observer: @escaping ([String: Any]?) -> Void) -> (id: UUID, state: [String: Any])? {
        guard ready, !closed else { return nil }
        let id = UUID()
        stateObservers[id] = observer
        return (id, state)
    }

    func removeStateObserver(_ id: UUID) {
        stateObservers.removeValue(forKey: id)
    }

    /// Hold the retention entry while a socket query waits for readiness or
    /// runs JavaScript. Long-lived watches never keep this pin.
    func beginAgentQuery() {
        guard !closed else { return }
        activeQueries += 1
        if let panel { MarkdownRendererCache.shared.queryStarted(panel) }
    }

    func endAgentQuery() {
        guard activeQueries > 0 else { return }
        activeQueries -= 1
        if let panel { MarkdownRendererCache.shared.queryFinished(panel) }
    }

    /// Wait for both the page bridge and its first content revision. The token
    /// lets a timed-out socket request remove its callback from the renderer.
    @discardableResult
    func whenReadyAndRendered(_ completion: @escaping (Bool) -> Void) -> UUID? {
        guard !closed, !failure else {
            completion(false)
            return nil
        }
        if ready, renderedRevision != nil {
            completion(true)
            return nil
        }
        let id = UUID()
        renderWaiters[id] = completion
        return id
    }

    func cancelReadyAndRenderedWait(_ id: UUID) {
        renderWaiters.removeValue(forKey: id)
        revisionWaiters.removeValue(forKey: id)
    }

    /// C11H-228: waits until the panel's content as it is now has rendered
    /// (its own revision, not an earlier one), or fails with the render.
    private var revisionWaiters: [UUID: (target: Int, completion: (Bool) -> Void)] = [:]

    /// The revision that carries the panel's current content: the one loaded
    /// now, or the next load when the panel's text has not been sent yet.
    func currentContentRevision() -> Int {
        let content = restoreContentBeforeReload ?? panel?.content
        return loadedContent != nil && loadedContent == content ? revision : revision + 1
    }

    @discardableResult
    func whenCurrentContentRendered(_ completion: @escaping (Bool) -> Void) -> UUID? {
        guard !closed, !failure, panel != nil else {
            completion(false)
            return nil
        }
        let target = currentContentRevision()
        if ready, let rendered = renderedRevision, rendered >= target {
            completion(true)
            return nil
        }
        let id = UUID()
        revisionWaiters[id] = (target, completion)
        return id
    }

    private func resolveRenderWaiters(success: Bool) {
        let waiters = Array(renderWaiters.values)
        renderWaiters.removeAll()
        waiters.forEach { $0(success) }
        // A failed render settles every content wait; a success only those it reaches.
        let due = revisionWaiters.filter { !success || $0.value.target <= (renderedRevision ?? -1) }
        for (id, _) in due { revisionWaiters.removeValue(forKey: id) }
        due.values.forEach { $0.completion(success) }
    }

    /// Updates the query cache and notifies watches from a native-initiated
    /// WebKit query. Hidden workspaces can throttle requestAnimationFrame, so
    /// command results must not depend on a later bridge state message.
    func publishObservedState(_ value: [String: Any]) {
        guard !closed else { return }
        state = value
        readerOutline.update(from: value)
        for observer in stateObservers.values { observer(value) }
        panel?.publishRendererState(value)
    }

    /// Native callers use JSON arguments, never interpolate document text into JS.
    func call(_ method: String, arguments: [Any] = [], completion: ((Result<Any, Error>) -> Void)? = nil) {
        guard ready, !closed else {
            completion?(.failure(URLError(.resourceUnavailable)))
            return
        }
        activeQueries += 1
        if let panel { MarkdownRendererCache.shared.queryStarted(panel) }
        webView.callAsyncJavaScript(
            "return await window.c11md[method](...args)",
            arguments: ["method": method, "args": arguments], in: nil, in: .page
        ) { [self] result in
            // Completion may issue the next step of a restore. Keep this pin
            // until that continuation has had the chance to add its own pin.
            completion?(result)
            activeQueries -= 1
            if let panel { MarkdownRendererCache.shared.queryFinished(panel) }
        }
    }

    func captureReadingPosition(completion: @escaping (MarkdownReadingPosition) -> Void) {
        let fallback = MarkdownReadingPosition(state: state) ?? panel?.readingPosition ?? MarkdownReadingPosition()
        guard ready, !closed else { completion(fallback); return }
        // The cache tracks this capture separately from agent/native queries;
        // a concurrent query increments its epoch and invalidates the capture.
        webView.callAsyncJavaScript("return window.c11md.visible()", arguments: [:], in: nil, in: .page) { result in
            let position: MarkdownReadingPosition?
            if case .success(let value) = result, let state = value as? [String: Any] {
                position = MarkdownReadingPosition(state: state)
            } else { position = nil }
            completion(position ?? fallback)
        }
    }

    func advanceNavigation(to token: Int) {
        guard token >= navigationToken else { return }
        navigationToken = token
        activePeekRequestID = nil
        guard pendingNavigationToken != token else { return }
        pendingRestorePosition = nil
        pendingNavigationFragment = nil
        hasPendingNavigation = false
        pendingNavigationToken = token
    }

    func prepareNavigation(position: MarkdownReadingPosition?, fragment: String?, navigationToken: Int) {
        guard navigationToken == self.navigationToken else { return }
        pendingRestorePosition = position
        pendingNavigationFragment = fragment
        hasPendingNavigation = true
        pendingNavigationToken = navigationToken
        panel?.clearPendingNavigation()
    }

    func navigateWithinDocument(position: MarkdownReadingPosition?, fragment: String?, navigationToken: Int) {
        guard navigationToken == self.navigationToken else { return }
        panel?.clearPendingNavigation()
        if let position {
            restoreReadingPosition(position, revision: revision, navigationToken: navigationToken, completion: {})
        } else if let fragment {
            call("navigateFragment", arguments: [fragment]) { [weak self] result in
                guard let self, self.navigationToken == navigationToken else { return }
                guard case .success(let value) = result,
                      (value as? [String: Any])?["ok"] as? Bool == false else { return }
                self.call("showBrokenAnchorSuggestions", arguments: [fragment])
            }
        }
    }

    private func finishRender(_ revision: Int) {
        guard !closed, revision == self.revision else { return }
        renderedRevision = revision
        publishCorpusSnapshot()
        resolveRenderWaiters(success: true)
#if DEBUG
        let elapsed = (ProcessInfo.processInfo.systemUptime - startedAt) * 1000
        dlog("markdown.renderer.ready panel=\(panel?.id.uuidString ?? "unknown") elapsedMs=\(String(format: "%.3f", elapsed))")
#endif
    }

    func publishCorpusSnapshot() {
        guard let panel, ready, !closed else { return }
        let snapshot = panel.corpusSnapshot
        let currentPath = panel.corpusCurrentPath
        let key = "\(snapshot.revision)\u{0}\(currentPath ?? "")"
        guard key != lastCorpusPublishedKey else { return }
        lastCorpusPublishedKey = key
#if DEBUG
        let submitStartedAt = ProcessInfo.processInfo.systemUptime
#endif
        call("setCorpusJSON", arguments: [snapshot.bridgeJSON, currentPath as Any? ?? NSNull()])
#if DEBUG
        let elapsedMs = (ProcessInfo.processInfo.systemUptime - submitStartedAt) * 1000
        dlog("markdown.corpus.publish.submit revision=\(snapshot.revision) bytes=\(snapshot.bridgeJSON.utf8.count) mainMs=\(String(format: "%.3f", elapsedMs))")
#endif
    }

    private func restoreReadingPosition(
        _ position: MarkdownReadingPosition,
        revision: Int,
        navigationToken: Int,
        completion: (() -> Void)? = nil
    ) {
        call("setSourceMode", arguments: [position.sourceMode]) { [weak self] _ in
            guard let self, !self.closed, self.navigationToken == navigationToken else { return }
            let scroll = {
                guard self.navigationToken == navigationToken else { return }
                self.call("scrollToLine", arguments: [position.line, position.offset]) { [weak self] result in
                    guard let self, !self.closed, self.navigationToken == navigationToken else { return }
#if DEBUG
                    if case .success(let value) = result, let state = value as? [String: Any],
                       let actual = MarkdownReadingPosition(state: state) {
                        dlog("markdown.renderer.restored panel=\(self.panel?.id.uuidString ?? "unknown") line=\(actual.line) offset=\(actual.offset) width=\(self.webView.frame.width) height=\(self.webView.frame.height)")
                    }
#endif
                    if let completion { completion() }
                    else { self.finishRender(revision) }
                }
            }
            let restoreFindPopover = {
                guard self.navigationToken == navigationToken else { return }
                guard position.findOpen else { scroll(); return }
                self.call("openFind", arguments: [self.webView.allowsPanelFocus]) { [weak self] _ in
                    guard self?.navigationToken == navigationToken else { return }
                    scroll()
                }
            }
            if position.findQuery.isEmpty { restoreFindPopover() }
            else { self.call("find", arguments: [position.findQuery]) { [weak self] _ in
                guard self?.navigationToken == navigationToken else { return }
                restoreFindPopover()
            } }
        }
    }

    func synchronize() {
        guard !closed, let panel else { return }
        if recovery.contentChanged(to: panel.content) == .recreateRenderer {
            recreateWebView(for: panel)
            return
        }
        guard ready else { return }
        webView.pageZoom = 1
        let appearance = webView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? "dark" : "light"
        let settings = ["theme": panel.theme, "typeface": panel.typeface,
                        "scale": String(panel.fontScale), "outline": panel.outlineOpen.map(String.init) ?? "auto",
                        "appearance": appearance]
        if settings != loadedSettings {
            loadedSettings = settings
            call("setSettings", arguments: [["theme": panel.theme, "typeface": panel.typeface, "scale": panel.fontScale,
                                             "outlineOpen": panel.outlineOpen as Any? ?? "auto", "osAppearance": appearance,
                                             "strings": Self.localizedStrings]]) { [weak self] result in
                guard case .success(let value) = result,
                      let state = value as? [String: Any] else { return }
                self?.publishObservedState(state)
            }
        }
        let content = restoreContentBeforeReload ?? panel.content
        if loadedContent != content || loadedDocumentPath != panel.filePath {
            loadedContent = content
            loadedDocumentPath = panel.filePath
            // Relative images resolve against the folder of the document now shown, not the first one.
            webView.schemeHandler?.retargetDocument(to: Self.documentImageDirectory(for: panel))
            revision += 1
            call("load", arguments: [["markdown": content, "documentPath": panel.filePath ?? "",
                                      // C11-719: a linked machine's show has no local base; its address stands in.
                                      "baseURL": (panel.remoteShowKey == nil ? panel.filePath : nil)
                                          .map { URL(fileURLWithPath: $0).absoluteString } ?? "",
                                      "revision": revision]]) { [weak self] result in
                guard case .success(let value) = result,
                      let state = value as? [String: Any] else { return }
                self?.publishObservedState(state)
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !closed, message.webView === webView, message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.scheme == MarkdownAssetPolicy.viewerScheme,
              message.frameInfo.request.url?.host == "bundle",
              let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        switch type {
        case "ready":
            let effect = recovery.bridgeReady(version: body["version"] as? Int)
            syncFailureFlag()
            guard effect == .clearFailure || effect == .boot else { return }
            ready = true
            loadRegistryChoices()
            synchronize()
            MarkdownRendererCache.shared.reconsider()
        case "state":
            if let value = body["state"] as? [String: Any] {
                updateReaderState(value)
                publishObservedState(value)
            }
        case "error":
            if body["code"] as? String == "render_failed" {
                recovery.renderFailed()
                syncFailureFlag()
            }
        case "rendered":
            if let value = body["revision"] as? Int {
                _ = recovery.rendered(revision: value, currentRevision: revision)
                syncFailureFlag()
                let finishNavigation: () -> Void = { [weak self] in
                    guard let self else { return }
                    let capturedContent = self.restoreContentBeforeReload
                    self.restoreContentBeforeReload = nil
                    if let capturedContent {
                        self.panel?.clearReadingContent(ifMatching: capturedContent)
                        guard let panel = self.panel else {
                            self.finishRender(value)
                            return
                        }
                        guard panel.content != capturedContent else {
                            self.finishRender(value)
                            return
                        }
                        // Keep the host hidden until the bridge has applied its
                        // same-document capture/restore to the latest content.
                        self.renderedRevision = nil
                        self.synchronize()
                    } else {
                        self.finishRender(value)
                    }
                }
                if let position = pendingRestorePosition {
                    guard pendingNavigationToken == navigationToken else {
                        pendingRestorePosition = nil
                        pendingNavigationFragment = nil
                        hasPendingNavigation = false
                        finishRender(value)
                        return
                    }
                    pendingRestorePosition = nil
                    hasPendingNavigation = false
                    pendingNavigationFragment = nil
                    restoreReadingPosition(
                        position,
                        revision: value,
                        navigationToken: pendingNavigationToken,
                        completion: finishNavigation
                    )
                } else if hasPendingNavigation {
                    guard pendingNavigationToken == navigationToken else {
                        hasPendingNavigation = false
                        pendingNavigationFragment = nil
                        finishRender(value)
                        return
                    }
                    hasPendingNavigation = false
                    let fragment = pendingNavigationFragment
                    let navigationToken = pendingNavigationToken
                    pendingNavigationFragment = nil
                    if let fragment {
                        call("navigateFragment", arguments: [fragment]) { [weak self] result in
                            guard let self, self.navigationToken == navigationToken else { return }
                            if case .success(let value) = result,
                               (value as? [String: Any])?["ok"] as? Bool == false {
                                self.call("showBrokenAnchorSuggestions", arguments: [fragment])
                            }
                            finishNavigation()
                        }
                    } else { finishNavigation() }
                } else { finishRender(value) }
            }
        case "link":
            if let href = body["href"] as? String, href.utf8.count <= 16 * 1024 {
                let modifiers = body["modifiers"] as? [String: Bool] ?? [:]
                let position = (body["position"] as? [String: Any]).flatMap { MarkdownReadingPosition(state: $0) }
                guard body["localOnly"] as? Bool != true else { break }
                // A link the operator clicked in the document (C11H-260).
                _ = PanelLineage.shared.withOrigin(.operator) {
                    routeLink(href, modifiers: modifiers, position: position)
                }
            }
        case "peek":
            guard let requestID = body["id"] as? Int, requestID >= 0 else { return }
            if body["action"] as? String == "hide" {
                activePeekRequestID = requestID
                call("hideLinkPeek", arguments: [requestID])
            } else if let href = body["href"] as? String, href.utf8.count <= 16 * 1024 {
                routePeek(href, requestID: requestID, rect: body["rect"] as? [String: Any] ?? [:])
            }
        case "corpusNavigate":
            guard let panel, panel.remoteShowKey == nil,
                  let path = body["path"] as? String,
                  path.utf8.count <= 16 * 1024,
                  let originValue = body["origin"] as? String,
                  let origin = MarkdownNavigationOrigin(rawValue: originValue),
                  origin == .palette || origin == .backlink else { return }
            let fragment = (body["fragment"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(512)) }
            let snapshot = panel.corpusSnapshot
            guard snapshot.validatesNavigation(
                path: path,
                fragment: fragment,
                origin: origin,
                currentPath: panel.corpusCurrentPath
            ) else { return }
            Task { @MainActor [weak panel] in
                _ = await panel?.navigate(
                    to: URL(fileURLWithPath: path).standardizedFileURL,
                    fragment: fragment,
                    origin: origin
                )
            }
        case "copy":
            guard let text = body["text"] as? String, text.utf8.count <= 1024 * 1024 else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case "outlineDismiss":
            panel?.recordPageOutlineDismissal()
        case "escapeUnhandled":
            _ = panel?.dismissReaderOverlay(pageConsumedEscape: false)
        default: break
        }
    }

    private func updateReaderState(_ value: [String: Any]) {
        state = value
        readerReadout.update(MarkdownReaderReadout(
            headingPath: value["heading_path"] as? [String] ?? [],
            progress: min(max(value["progress"] as? Double ?? 0, 0), 1),
            minutesLeft: max(0, value["minutes_left"] as? Int ?? 0),
            mode: value["mode"] as? String ?? "read"
        ))

        let find = value["find"] as? [String: Any]
        let query = find?["query"] as? String ?? ""
        let findOpen = find?["open"] as? Bool ?? !query.isEmpty
        readerFind.update((findOpen || !query.isEmpty) ? MarkdownReaderFindSnapshot(
            isOpen: findOpen,
            query: query,
            matches: max(0, find?["matches"] as? Int ?? 0),
            current: max(0, find?["current"] as? Int ?? 0)
        ) : nil)

        readerOutline.update(from: value)
    }

    private func loadRegistryChoices() {
        call("themes") { [weak self] result in
            guard case .success(let value) = result,
                  let entries = value as? [[String: Any]] else { return }
            self?.themeChoices = entries.compactMap { entry in
                guard let id = entry["id"] as? String, let label = entry["label"] as? String else { return nil }
                return MarkdownReaderThemeChoice(
                    id: id,
                    label: label,
                    scheme: entry["scheme"] as? String ?? "system",
                    defaultTypeface: entry["defaultTypeface"] as? String ?? "serif"
                )
            }
        }
        call("typefaces") { [weak self] result in
            guard case .success(let value) = result,
                  let entries = value as? [[String: Any]] else { return }
            self?.typefaceChoices = entries.compactMap { entry in
                guard let id = entry["id"] as? String, let label = entry["label"] as? String else { return nil }
                return MarkdownReaderTypefaceChoice(
                    id: id,
                    label: label,
                    family: entry["family"] as? String ?? "",
                    measure: entry["measure"] as? Double,
                    leading: entry["leading"] as? Double
                )
            }
        }
    }

    static func shouldOpenTargetInNewPanel(
        _ target: MarkdownLinkTarget,
        metaHeld: Bool,
        defaultIsNewPanel: Bool
    ) -> Bool {
        guard case .markdown = target else { return false }
        return metaHeld != defaultIsNewPanel
    }

    @discardableResult
    func routeLink(
        _ href: String,
        modifiers: [String: Bool],
        position: MarkdownReadingPosition?
    ) -> Task<Void, Never>? {
        // c11 links are consumed only by the isolated native activation adapter.
        // The page-world link message (and link preview) cannot grant intent.
        guard !PanelLinkTarget.isLink(href) else { return nil }
        guard let panel, let filePath = panel.filePath else { return nil }
        let linkTarget = MarkdownLinkTarget.resolve(href, documentPath: filePath)
        // C11-719: a file a linked machine showed keeps every click inside its fence.
        if panel.remoteShowKey != nil { return routeRemoteShowLink(linkTarget, panel: panel) }
        let opensNewPanel = Self.shouldOpenTargetInNewPanel(
            linkTarget,
            metaHeld: modifiers["meta"] == true,
            defaultIsNewPanel: UserDefaults.standard.bool(forKey: "markdown.links.openInNewPanel")
        )
        switch linkTarget {
        case .anchor:
            guard let encoded = href.hasPrefix("#") ? String(href.dropFirst()) : nil,
                  let fragment = encoded.removingPercentEncoding,
                  !fragment.isEmpty else { return nil }
            let navigationToken = panel.beginNavigationIntent()
            let targetURL = URL(fileURLWithPath: filePath)
            return Task { @MainActor [weak panel] in
                _ = await panel?.navigateFromDocumentLink(
                    to: targetURL,
                    fragment: fragment,
                    position: position,
                    pageAlreadyHandled: true,
                    navigationToken: navigationToken
                )
            }
        case .blocked: return nil
        case .markdown(let url):
            let fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment
            let navigationToken = panel.beginNavigationIntent()
            if opensNewPanel {
                return openMarkdownPanel(url, fragment: fragment, source: panel, navigationToken: navigationToken)
            } else {
                return Task { @MainActor [weak panel] in
                    _ = await panel?.navigateFromDocumentLink(
                        to: url,
                        fragment: fragment,
                        position: position,
                        pageAlreadyHandled: false,
                        navigationToken: navigationToken
                    )
                }
            }
        case .web(let url):
            openC11WebLink(
                url,
                sourceWorkspaceId: panel.workspaceId,
                sourcePanelId: panel.id,
                optionHeld: modifiers["alt"] == true,
                externalOpener: externalOpener
            )
        case .mailto(let url):
            _ = externalOpener(url)
        }
        return nil
    }

    /// Hands a URL to another app (the default browser, Mail). Tests replace it.
    var externalOpener: (URL) -> Bool = { NSWorkspace.shared.open($0) }

    /// C11-719: a click in a linked machine's show. A web link opens in a
    /// fenced viewer of that machine; an anchor is the page's own scroll;
    /// anything else is refused where the operator can see it. Nothing here
    /// reads this Mac's disk or reaches `openC11WebLink` or `externalOpener`.
    private func routeRemoteShowLink(_ target: MarkdownLinkTarget, panel: MarkdownPanel) -> Task<Void, Never>? {
        switch ShowMarkdownLink.decide(target) {
        case .inPage:
            return nil
        case .fencedViewer(let url):
            return ShowViewerController.shared.openOperatorLink(
                url, fromMarkdownViewer: panel.id,
                operatorStillHere: { [weak self] in self?.operatorIsHere ?? false }
            ) { [weak self] line in
                self?.showLinkRefusal(line)
            }
        case .refused:
            showLinkRefusal(ShowViewerController.Reason.linkOutsideShow)
            return nil
        }
    }

    /// Whether the operator is still in this viewer: its window is key and
    /// focus is inside its web view.
    private var operatorIsHere: Bool {
        guard let window = webView.window, window.isKeyWindow, let responder = window.firstResponder as? NSView else {
            return false
        }
        return responder.isDescendant(of: webView)
    }

    private func showLinkRefusal(_ line: String) {
        webView.panelLinkActivation?.showText(line, sticky: false)
    }

    private func openMarkdownPanel(
        _ target: URL,
        fragment: String?,
        source panel: MarkdownPanel,
        navigationToken: Int
    ) -> Task<Void, Never> {
        let creation = PanelLineage.shared.captureCreation()
        return Task { @MainActor [weak panel] in
            guard let panel,
                  case .ready(let path, _, _, let scopeRootPath) = await panel.prepareDocumentLink(target),
                  panel.isCurrentNavigation(navigationToken),
                  let workspace = AppDelegate.shared?.workspaceContainingPanel(
                    panelId: panel.id,
                    preferredWorkspaceId: panel.workspaceId
                  )?.workspace,
                  let pane = workspace.paneId(forPanelId: panel.id) else { return }
            _ = PanelLineage.shared.replay(creation) {
                workspace.newMarkdownPanel(
                    inPane: pane,
                    filePath: path,
                    fragment: fragment,
                    focus: true,
                    initialNavigationOrigin: .documentLink,
                    initialNavigationScopeRootPath: scopeRootPath
                )
            }
        }
    }

    func routePeek(_ href: String, requestID: Int, rect: [String: Any]) {
        // C11-719: a linked machine's show has no file on this Mac to preview.
        guard let panel, panel.remoteShowKey == nil, let filePath = panel.filePath else { return }
        let navigationToken = panel.currentNavigationToken
        let targetURL: URL
        let fragment: String?
        switch MarkdownLinkTarget.resolve(href, documentPath: filePath) {
        case .anchor:
            guard href.hasPrefix("#"), let decoded = String(href.dropFirst()).removingPercentEncoding,
                  !decoded.isEmpty else { return }
            targetURL = URL(fileURLWithPath: filePath)
            fragment = decoded
        case .markdown(let url):
            targetURL = url
            fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)?.fragment
        case .web, .mailto, .blocked:
            return
        }
        activePeekRequestID = requestID
        Task { @MainActor [weak self, weak panel] in
            guard let self, let panel,
                  case .ready(let path, let content, _, _) = await panel.prepareDocumentLink(
                    targetURL,
                    maximumContentBytes: MarkdownNavigationPolicy.maximumPeekContentBytes
                  ),
                  panel.isCurrentNavigation(navigationToken),
                  self.navigationToken == navigationToken,
                  self.activePeekRequestID == requestID,
                  let markdown = content ?? (Self.resolvedPath(path) == panel.filePath.map(Self.resolvedPath) ? panel.content : nil),
                  markdown.utf8.count <= MarkdownNavigationPolicy.maximumPeekContentBytes else { return }
            self.call("showLinkPeek", arguments: [requestID, path, fragment as Any? ?? NSNull(), markdown, rect])
        }
    }

    private static func resolvedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Only our single initial top-level entry is allowed. Every document
        // navigation, download, redirect, target=_blank and frame is denied.
        let initial = !entryNavigationAdmitted && navigationAction.navigationType == .other
            && navigationAction.targetFrame?.isMainFrame == true
            && navigationAction.request.url == MarkdownAssetPolicy.entryURL
        if initial { entryNavigationAdmitted = true }
        decisionHandler(initial ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        webView.evaluateJavaScript("typeof window.c11md === 'object'") { [weak self] value, error in
            guard let self, webView === self.webView else { return }
            if error != nil || value as? Bool != true {
                self.recovery.renderFailed()
                self.syncFailureFlag()
            }
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        recovery.renderFailed()
        syncFailureFlag()
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView else { return }
        recovery.renderFailed()
        syncFailureFlag()
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !closed, webView === self.webView else { return }
        let effect = recovery.webContentTerminated(content: panel?.content ?? "")
        syncFailureFlag()
        if effect == .reloadPage { beginInPlaceReload() }
    }

    private func syncFailureFlag() {
        let failed = recovery.showsFailure
        if failure != failed { failure = failed }
    }

    /// Reloads the bridge in the current web view after its content process died once.
    private func beginInPlaceReload() {
        pendingRestorePosition = MarkdownReadingPosition(state: state)
        pendingNavigationToken = navigationToken
        ready = false
        lastCorpusPublishedKey = nil
        renderedRevision = nil
        entryNavigationAdmitted = false
        loadedContent = nil
        loadedSettings = [:]
        webView.load(URLRequest(url: MarkdownAssetPolicy.entryURL))
    }

    /// Replaces the web view after a second termination. The panel and its error
    /// overlay stay; the overlay clears when the new page posts `rendered`.
    private func recreateWebView(for panel: MarkdownPanel) {
        retire(webView)
        let created = Self.makeWebView(panel: panel)
        webView = created
        adopt(created)
        webViewGeneration += 1
        ready = false
        lastCorpusPublishedKey = nil
        renderedRevision = nil
        entryNavigationAdmitted = false
        loadedContent = nil
        loadedSettings = [:]
        pendingRestorePosition = MarkdownReadingPosition(state: state)
        pendingNavigationToken = navigationToken
        created.load(URLRequest(url: MarkdownAssetPolicy.entryURL))
    }

    /// The folder relative images are served from: the shown file's own.
    /// C11-719: none for a linked machine's show, whose address names no
    /// folder on this Mac.
    static func documentImageDirectory(for panel: MarkdownPanel) -> URL? {
        guard panel.remoteShowKey == nil else { return nil }
        return panel.filePath.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
    }

    private static func makeWebView(panel: MarkdownPanel) -> MarkdownWKWebView {
        let root = Bundle.main.resourceURL?.appendingPathComponent("markdown-viewer", isDirectory: true)
        let policy = MarkdownAssetPolicy(
            bundle: root.flatMap(MarkdownAssetRoot.init(directory:)),
            document: documentImageDirectory(for: panel).flatMap(MarkdownAssetRoot.init(directory:))
        )
        let config = WKWebViewConfiguration()
        config.processPool = processPool
        config.websiteDataStore = dataStore
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        let scheme = MarkdownSchemeHandler(policy: policy)
        config.setURLSchemeHandler(scheme, forURLScheme: MarkdownAssetPolicy.viewerScheme)
        config.setURLSchemeHandler(scheme, forURLScheme: MarkdownAssetPolicy.imageScheme)
        PanelLinkActivation.installScript(in: config)
        let webView = MarkdownWKWebView(frame: NSRect(origin: .zero, size: panel.lastKnownViewportSize), configuration: config)
        // C11-719: a linked machine's show opens no c11 panel link, as no other viewer of a show does.
        webView.panelLinkActivation = PanelLinkActivation(webView: webView, isMarkdownRenderer: true,
                                                          refusesPanelLinks: panel.remoteShowKey != nil)
        webView.showsLinkedMachine = panel.remoteShowKey != nil
        // A force-click preview would fetch the link outside any fence.
        if webView.showsLinkedMachine { webView.allowsLinkPreview = false }
        webView.schemeHandler = scheme
        webView.allowsMagnification = false
        webView.allowsBackForwardNavigationGestures = false
        webView.pageZoom = 1
        webView.setValue(false, forKey: "drawsBackground")
        return webView
    }

    private func adopt(_ webView: MarkdownWKWebView) {
        webView.renderer = self
        webView.onViewportSizeChange = { [weak panel] size in panel?.rememberViewportSize(size) }
        webView.onShowPanelDetails = { [weak panel] in
            guard let panel else { return }
            PanelManifestViewerWindowController.show(
                workspaceId: panel.workspaceId,
                surfaceId: panel.id,
                kind: .markdown
            )
        }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.configuration.userContentController.add(self, name: "c11md")
    }

    private func retire(_ webView: MarkdownWKWebView) {
        webView.stopLoading()
        webView.renderer = nil
        webView.onShowPanelDetails = nil
        webView.onViewportSizeChange = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "c11md")
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    private static var localizedStrings: [String: String] { [
        "copy": String(localized: "markdown.reader.copy", defaultValue: "Copy"),
        "copied": String(localized: "markdown.reader.copied", defaultValue: "Copied"),
        "copyLink": String(localized: "markdown.reader.copyLink", defaultValue: "Copy link"),
        "expand": String(localized: "markdown.reader.expand", defaultValue: "Expand"),
        "close": String(localized: "markdown.reader.close", defaultValue: "Close"),
        "diagram": String(localized: "markdown.reader.diagram", defaultValue: "Diagram"),
        "diagramError": String(localized: "markdown.reader.diagramError", defaultValue: "Could not render diagram"),
        "imageBlocked": String(localized: "markdown.reader.imageBlocked", defaultValue: "Image blocked"),
        "notes": String(localized: "markdown.reader.notes", defaultValue: "Notes"),
        "back": String(localized: "markdown.reader.back", defaultValue: "Back"),
        "source": String(localized: "markdown.reader.source", defaultValue: "Source"),
        "frontmatter": String(localized: "markdown.reader.frontmatter", defaultValue: "Frontmatter"),
        "outlineTitle": String(localized: "markdown.reader.outline.title", defaultValue: "Outline"),
        "outlineFilter": String(localized: "markdown.reader.outline.filter", defaultValue: "Filter outline"),
        "outlineEmpty": String(localized: "markdown.reader.outline.empty", defaultValue: "No headings"),
        "outlineNoMatches": String(localized: "markdown.reader.outline.noMatches", defaultValue: "No headings match"),
        "outlineClearFilter": String(localized: "markdown.reader.outline.clearFilter", defaultValue: "Clear filter"),
        "outlineSummary": String(localized: "markdown.reader.outline.summary", defaultValue: "%d min · %d words · %d lines"),
        "outlineTaskCount": String(localized: "markdown.reader.outline.taskCount", defaultValue: "%d of %d tasks complete"),
        "findOpen": String(localized: "markdown.reader.find.open", defaultValue: "Find (⌘F)"),
        "findPlaceholder": String(localized: "markdown.reader.find.placeholder", defaultValue: "Find in document"),
        "findPrevious": String(localized: "markdown.reader.find.previous", defaultValue: "Previous match"),
        "findNext": String(localized: "markdown.reader.find.next", defaultValue: "Next match"),
        "findClose": String(localized: "markdown.reader.find.close", defaultValue: "Close find"),
        "findCount": String(localized: "markdown.reader.find.count", defaultValue: "%d / %d"),
        "corpusOutline": String(localized: "markdown.corpus.outline", defaultValue: "Outline"),
        "corpusBacklinks": String(localized: "markdown.corpus.backlinks", defaultValue: "Referenced by"),
        "corpusFilter": String(localized: "markdown.corpus.filter", defaultValue: "Filter references"),
        "corpusDocument": String(localized: "markdown.corpus.document", defaultValue: "This document"),
        "corpusSection": String(localized: "markdown.corpus.section", defaultValue: "This section"),
        "corpusNoReferences": String(localized: "markdown.corpus.noReferences", defaultValue: "No references"),
        "corpusIndexing": String(localized: "markdown.corpus.indexing", defaultValue: "Indexing documents…"),
        "corpusSearch": String(localized: "markdown.corpus.search", defaultValue: "Search files and headings"),
        "corpusNoMatches": String(localized: "markdown.corpus.noMatches", defaultValue: "No matching files or headings"),
        "corpusFile": String(localized: "markdown.corpus.file", defaultValue: "File"),
        "corpusHeading": String(localized: "markdown.corpus.heading", defaultValue: "Heading"),
        "corpusHint": String(localized: "markdown.corpus.hint", defaultValue: "Jump to a file or heading"),
        "corpusTicketStatus": String(localized: "markdown.corpus.ticket.status", defaultValue: "Status"),
        "corpusLine": String(localized: "markdown.corpus.line", defaultValue: "line"),
        "corpusMore": String(localized: "markdown.corpus.more", defaultValue: "%d more references"),
        "brokenAnchorTitle": String(localized: "markdown.reader.navigation.brokenAnchor", defaultValue: "Heading “%s” not found. Closest headings:"),
        "linkPeekTitle": String(localized: "markdown.reader.navigation.preview", defaultValue: "Preview")
    ] }
}

extension MarkdownWebRenderer: MarkdownPanelReaderCommanding {
    var readerOutlineIsOpen: Bool { readerOutline.value.isOpen }

    func call(_ method: String) {
        call(method, arguments: [])
    }

    func openFind(focusAllowed: Bool) {
        call("openFind", arguments: [focusAllowed])
    }
}
