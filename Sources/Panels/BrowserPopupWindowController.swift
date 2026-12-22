import AppKit
import Bonsplit
import ObjectiveC
import WebKit

func browserPopupContentRect(
    requestedWidth: CGFloat?,
    requestedHeight: CGFloat?,
    requestedX: CGFloat?,
    requestedTopY: CGFloat?,
    visibleFrame: NSRect,
    defaultWidth: CGFloat = 800,
    defaultHeight: CGFloat = 600,
    minWidth: CGFloat = 200,
    minHeight: CGFloat = 150
) -> NSRect {
    let clampedWidth = min(max(requestedWidth ?? defaultWidth, minWidth), visibleFrame.width)
    let clampedHeight = min(max(requestedHeight ?? defaultHeight, minHeight), visibleFrame.height)

    let x: CGFloat
    let y: CGFloat
    if let requestedX, let requestedTopY {
        x = max(visibleFrame.minX, min(requestedX, visibleFrame.maxX - clampedWidth))

        // Web content expresses popup Y as distance from the screen's top edge,
        // while AppKit window origins are bottom-up.
        let appKitY = visibleFrame.maxY - requestedTopY - clampedHeight
        y = max(visibleFrame.minY, min(appKitY, visibleFrame.maxY - clampedHeight))
    } else {
        x = visibleFrame.midX - clampedWidth / 2
        y = visibleFrame.midY - clampedHeight / 2
    }

    return NSRect(x: x, y: y, width: clampedWidth, height: clampedHeight)
}

/// Hosts a popup `CmuxWebView` in a standalone `NSPanel`, created when a page
/// calls `window.open()` (scripted new-window requests).
///
/// Lifecycle:
/// - The controller self-retains via `objc_setAssociatedObject` on its panel.
/// - Released in `windowWillClose(_:)` when the panel closes.
/// - The opener `BrowserPanel` also keeps a strong reference for deterministic
///   cleanup when the opener tab or workspace is closed.
/// NSPanel subclass that intercepts Cmd+W before the swizzled
/// `cmux_performKeyEquivalent` can dispatch it to the main menu's
/// "Close Tab" action (which would close the parent browser tab).
private class BrowserPopupPanel: NSPanel {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Cmd+W: close this popup panel only
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command,
           event.charactersIgnoringModifiers == "w" {
            #if DEBUG
            dlog("popup.panel.cmdW close")
            #endif
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class BrowserPopupWindowController: NSObject, NSWindowDelegate {

    static let maxNestingDepth = 3

    let webView: CmuxWebView
    private let panel: NSPanel
    private let urlLabel: NSTextField
    private weak var openerPanel: BrowserPanel?
    private weak var parentPopupController: BrowserPopupWindowController?
    private let nestingDepth: Int
    private var titleObservation: NSKeyValueObservation?
    private var urlObservation: NSKeyValueObservation?
    private var childPopups: [BrowserPopupWindowController] = []
    private let popupUIDelegate: PopupUIDelegate
    private let popupNavigationDelegate: PopupNavigationDelegate
    private let downloadDelegate: BrowserDownloadDelegate
    /// The opener panel's gate, held strongly so a popup that outlives its
    /// opener still asks and still cannot stack prompts.
    private let externalOpenGate: BrowserExternalOpenGate
    private let externalOpenNoticePresenter = PanelLinkNoticePresenter()
    /// Real operator input to this popup, for the same click test the panel uses.
    fileprivate(set) var lastOperatorInputAt: Date?
    /// C11H-377: the opener panel's dialog gate (one rate limit for the panel
    /// and its popups), and this popup's notices.
    let dialogGate: BrowserJSDialogGate
    fileprivate let pageGuardNoticePresenter = PanelLinkNoticePresenter()

    private static var associatedObjectKey: UInt8 = 0

    /// C11H-390 test seam: logic tests build popups through the real
    /// construction path without putting a window on screen.
    static var presentsWindows = true

    init(
        configuration: WKWebViewConfiguration,
        windowFeatures: WKWindowFeatures,
        openerPanel openerPanel: BrowserPanel?,
        parentPopupController: BrowserPopupWindowController? = nil,
        nestingDepth: Int = 0,
        takesKey: Bool = true
    ) {
        self.openerPanel = openerPanel
        self.parentPopupController = parentPopupController
        self.nestingDepth = nestingDepth
        self.externalOpenGate = parentPopupController?.externalOpenGate
            ?? openerPanel?.externalOpenGate
            ?? BrowserExternalOpenGate()
        self.dialogGate = parentPopupController?.dialogGate
            ?? openerPanel?.dialogGate
            ?? BrowserJSDialogGate(isShowViewer: false)

        // Create popup web view with WebKit's supplied configuration (preserves
        // internal browsing-context state for opener linkage / postMessage).
        let webView = CmuxWebView(frame: .zero, configuration: configuration)
        // C11H-390: WebKit's popup configuration shares the opener's content
        // controller, so the popup keeps its handlers installed too.
        BrowserScriptHandlerLease.hold(for: webView)
        webView.allowsBackForwardNavigationGestures = true
        if #available(macOS 13.3, *) {
            webView.isInspectable = true
        }
        webView.customUserAgent = BrowserUserAgentSettings.safariUserAgent
        self.webView = webView

        // --- Window sizing from WKWindowFeatures ---
        let defaultWidth: CGFloat = 800
        let defaultHeight: CGFloat = 600
        let minWidth: CGFloat = 200
        let minHeight: CGFloat = 150

        let w = max(windowFeatures.width?.doubleValue ?? defaultWidth, minWidth)
        let h = max(windowFeatures.height?.doubleValue ?? defaultHeight, minHeight)

        // Screen-clamping: use opener's screen or main screen
        let screen = openerPanel?.webView.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let contentRect = browserPopupContentRect(
            requestedWidth: w,
            requestedHeight: h,
            requestedX: windowFeatures.x.map { CGFloat($0.doubleValue) },
            requestedTopY: windowFeatures.y.map { CGFloat($0.doubleValue) },
            visibleFrame: visibleFrame,
            defaultWidth: defaultWidth,
            defaultHeight: defaultHeight,
            minWidth: minWidth,
            minHeight: minHeight
        )

        // Style mask: titled + closable + resizable by default.
        // allowsResizing is a separate property from chrome-visibility flags
        // (toolbarsVisibility, menuBarVisibility, statusBarVisibility).
        var styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable]
        if windowFeatures.allowsResizing?.boolValue != false {
            styleMask.insert(.resizable)
        }

        let panel = BrowserPopupPanel(
            contentRect: contentRect,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        panel.identifier = NSUserInterfaceItemIdentifier("cmux.browser-popup")
        panel.level = NSWindow.Level.normal
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: minWidth, height: minHeight)
        panel.title = String(localized: "browser.popup.loadingTitle", defaultValue: "Loading\u{2026}")
        self.panel = panel

        let urlLabel = NSTextField(labelWithString: "")
        self.urlLabel = urlLabel

        // Build delegate objects before super.init so they can be assigned
        let uiDel = PopupUIDelegate()
        let navDel = PopupNavigationDelegate()
        let dlDel = BrowserDownloadDelegate()
        self.popupUIDelegate = uiDel
        self.popupNavigationDelegate = navDel
        self.downloadDelegate = dlDel

        super.init()
        webView.onOperatorInput = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = Date()
                self.lastOperatorInputAt = now
                guard self.dialogGate.waitingCount > 0 else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.dialogGate.operatorDidInteract(with: self.webView, at: now)
                }
            }
        }

        // --- URL label for phishing protection ---
        urlLabel.translatesAutoresizingMaskIntoConstraints = false
        urlLabel.font = .systemFont(ofSize: 11)
        urlLabel.textColor = .secondaryLabelColor
        urlLabel.lineBreakMode = .byTruncatingMiddle
        urlLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let containerView = NSView()
        containerView.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(urlLabel)
        containerView.addSubview(webView)
        webView.translatesAutoresizingMaskIntoConstraints = false

        panel.contentView = containerView
        NSLayoutConstraint.activate([
            urlLabel.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 4),
            urlLabel.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 8),
            urlLabel.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -8),
            urlLabel.heightAnchor.constraint(equalToConstant: 16),

            webView.topAnchor.constraint(equalTo: urlLabel.bottomAnchor, constant: 2),
            webView.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: containerView.bottomAnchor),
        ])

        // --- Delegates ---
        uiDel.controller = self
        navDel.controller = self
        navDel.downloadDelegate = dlDel
        webView.uiDelegate = uiDel
        webView.navigationDelegate = navDel
        webView.contextMenuDownloadDelegate = dlDel
        webView.opensDownloadElsewhere = { [weak openerPanel] in openerPanel?.opensDownloadElsewhere($0) ?? false }

        // Context menu "Open Link in New Tab" → open in opener's workspace,
        // not as a nested popup. Falls back to system browser if opener is gone.
        webView.onContextMenuOpenLinkInNewPanel = { [weak self] url in
            self?.openInOpenerPanel(url, fromOperatorMenu: true)
        }

        // --- KVO for title and URL ---
        titleObservation = webView.observe(\.title, options: [.new]) { [weak self] _, change in
            guard let newTitle = change.newValue ?? nil, !newTitle.isEmpty else { return }
            Task { @MainActor [weak self] in
                self?.panel.title = newTitle
            }
        }
        urlObservation = webView.observe(\.url, options: [.new]) { [weak self] _, change in
            let displayURL = change.newValue??.absoluteString ?? ""
            Task { @MainActor [weak self] in
                self?.urlLabel.stringValue = displayURL
            }
        }

        // --- Self-retention via associated object on panel ---
        objc_setAssociatedObject(panel, &Self.associatedObjectKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)

        panel.delegate = self

        #if DEBUG
        dlog("popup.init depth=\(nestingDepth) size=\(Int(contentRect.width))x\(Int(contentRect.height)) opener=\(openerPanel?.id.uuidString.prefix(5) ?? "nil")")
        #endif

        if Self.presentsWindows {
            // C11-725: a popup takes the keyboard only when the page that
            // opened it held it; otherwise it shows without taking keys.
            if takesKey {
                panel.makeKeyAndOrderFront(self)
            } else {
                panel.orderFront(self)
            }
        }
    }

    // MARK: - Child popup tracking

    func addChildPopup(_ child: BrowserPopupWindowController) {
        childPopups.append(child)
    }

    func removeChildPopup(_ child: BrowserPopupWindowController) {
        childPopups.removeAll { $0 === child }
    }

    // MARK: - Popup lifecycle

    func closePopup() {
        panel.close() // triggers windowWillClose
    }

    func closeAllChildPopups() {
        let children = childPopups
        childPopups.removeAll()
        for child in children {
            child.closeAllChildPopups()
            child.closePopup()
        }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        #if DEBUG
        dlog("popup.close depth=\(nestingDepth)")
        #endif

        closeAllChildPopups()

        // AppKit drops an attached sheet with its window without calling the
        // sheet's completion. Cancel this popup's app-link prompt (shared gate)
        // and end any other sheet with a non-proceeding answer.
        externalOpenGate.cancelPending(owner: ObjectIdentifier(webView))
        if let sheet = panel.attachedSheet {
            panel.endSheet(sheet, returnCode: .abort)
        }
        // C11H-377: a waiting dialog answers its safe default, and this
        // popup's downloads stop with it.
        dialogGate.flush(webView)
        downloadDelegate.cancelAll()

        webView.cmuxCloseInspectorBeforeHostTeardown()

        // Invalidate observations
        titleObservation?.invalidate()
        titleObservation = nil
        urlObservation?.invalidate()
        urlObservation = nil

        // Tear down web view
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil

        // Unregister from parent (opener panel or parent popup)
        openerPanel?.removePopupController(self)
        parentPopupController?.removeChildPopup(self)

        // Release self-retention
        objc_setAssociatedObject(panel, &Self.associatedObjectKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    func showPageGuardNotice(_ text: String) {
        pageGuardNoticePresenter.show(text: text, in: webView)
    }

    /// C11H-377, C11-725: the panel's rule in this popup. A window, or a link
    /// opened in the opener's workspace, only right after the operator's own
    /// input on this popup while it is on screen; a refusal shows the notice.
    func pageMayOpenWindow(sourceHost: String?) -> Bool {
        if BrowserNewPanelPolicy.allows(lastOperatorInput: lastOperatorInputAt, onScreen: browserWebViewIsOnScreen(webView)) {
            return true
        }
        showPageGuardNotice(BrowserPopupPolicy.notice(host: sourceHost ?? webView.url?.host))
        return false
    }

    // MARK: - Nested popup creation

    func createNestedPopup(
        configuration: WKWebViewConfiguration,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let nextDepth = nestingDepth + 1
        if nextDepth > Self.maxNestingDepth {
            #if DEBUG
            dlog("popup.nested.blocked depth=\(nextDepth) max=\(Self.maxNestingDepth)")
            #endif
            return nil
        }
        let child = BrowserPopupWindowController(
            configuration: configuration,
            windowFeatures: windowFeatures,
            openerPanel: openerPanel,
            parentPopupController: self,
            nestingDepth: nextDepth,
            takesKey: browserWebViewHasOperatorFocus(webView)
        )
        addChildPopup(child)
        return child.webView
    }

    func leavesOperatorOnlyServer(_ url: URL) -> Bool { openerPanel?.leavesOperatorOnlyServer(url) ?? false }

    /// Opens a link from the popup's page in the opener's workspace, or in
    /// the default browser once the opener is gone. A `file:` link needs the
    /// popup itself to show a local page, since the opener may have moved
    /// on; only http(s) goes to NSWorkspace, which would otherwise launch a
    /// local file or another app's URL (C11-505).
    func openInOpenerPanel(_ url: URL, fromOperatorMenu: Bool = false) {
        if url.isFileURL, webView.url?.isFileURL != true { return }
        if let openerPanel {
            openerPanel.openLinkInNewPanel(url: url, fromOperatorMenu: fromOperatorMenu,
                                           takesFocus: fromOperatorMenu || browserWebViewHasOperatorFocus(webView))
        } else if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
        }
    }

    /// A page in this popup asked to open another app (C11-510).
    @discardableResult
    func requestExternalOpen(
        _ url: URL,
        origin: BrowserExternalOpenOrigin,
        userClick: Bool
    ) -> BrowserExternalOpenGate.Outcome {
        externalOpenGate.request(
            url,
            origin: origin,
            userClick: userClick,
            host: .webView(
                webView,
                noticePresenter: externalOpenNoticePresenter,
                lastOperatorInputAt: { [weak self] in self?.lastOperatorInputAt }
            ) { [weak openerPanel] line in
                openerPanel?.appendExternalOpenLog(line)
            }
        )
    }

    // MARK: - Insecure HTTP prompt (parity with main browser)

    /// Shows the same 3-button insecure HTTP alert as the main browser.
    /// Reuses the global helpers from BrowserPanel.swift.
    fileprivate func presentInsecureHTTPAlert(
        for url: URL,
        in webView: WKWebView,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let host = BrowserInsecureHTTPSettings.normalizeHost(url.host ?? "") else {
            decisionHandler(.cancel)
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "browser.error.insecure.title", defaultValue: "Connection isn\u{2019}t secure")
        alert.informativeText = String(localized: "browser.error.insecure.message", defaultValue: "\(host) uses plain HTTP, so traffic can be read or modified on the network.\n\nOpen this URL in your default browser, or proceed in c11.")
        alert.addButton(withTitle: String(localized: "browser.openInDefaultBrowser", defaultValue: "Open in Default Browser"))
        alert.addButton(withTitle: String(localized: "browser.proceedInCmux", defaultValue: "Proceed in c11"))
        let cancelButton = alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        // C11-725: a page can raise this prompt; Return and Escape cancel.
        browserMakeCancelTheDefaultButton(of: alert, cancel: cancelButton)
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "browser.alwaysAllowHost", defaultValue: "Always allow this host in c11")

        let handleResponse: (NSApplication.ModalResponse) -> Void = { [weak alert] response in
            if browserShouldPersistInsecureHTTPAllowlistSelection(
                response: response,
                suppressionEnabled: alert?.suppressionButton?.state == .on
            ) {
                BrowserInsecureHTTPSettings.addAllowedHost(host)
            }
            switch response {
            case .alertFirstButtonReturn:
                // Open in default browser, cancel popup navigation
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
            case .alertSecondButtonReturn:
                // Proceed in popup
                decisionHandler(.allow)
            default:
                decisionHandler(.cancel)
            }
        }

        // Never app-modal: a popup can be navigated with no window on screen,
        // and `runModal()` would freeze every surface in the app until someone
        // dismissed an alert they cannot see. With no window to sheet onto the
        // safe default is Cancel, which leaves the navigation blocked.
        browserPresentModalAlert(
            alert,
            preferredWindow: webView.window ?? panel,
            safeDefaultResponse: BrowserInsecureHTTPPromptPolicy.unpromptedResponse,
            reasonForLog: "insecure HTTP popup navigation to \(host)",
            completion: handleResponse
        )
    }
}

// MARK: - PopupUIDelegate

private class PopupUIDelegate: NSObject, WKUIDelegate {
    weak var controller: BrowserPopupWindowController?

    func webViewDidClose(_ webView: WKWebView) {
        #if DEBUG
        dlog("popup.webViewDidClose")
        #endif
        controller?.closePopup()
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url, PanelLinkTarget.usesScheme(url) {
            PanelLinkActivation.log(target: url.absoluteString, origin: navigationAction.sourceFrame.securityOrigin.host,
                                    activation: "refused", result: "popup_cancelled")
            return nil
        }
        // External URL check: the page asked, so the operator decides.
        if let url = navigationAction.request.url,
           browserShouldOpenURLExternally(url) {
            controller?.requestExternalOpen(
                url,
                origin: BrowserExternalOpenOrigin(navigationAction: navigationAction, in: webView),
                userClick: navigationAction.navigationType == .linkActivated
            )
            return nil
        }

        let isScriptedPopup = browserNavigationShouldCreatePopup(
            navigationType: navigationAction.navigationType,
            modifierFlags: navigationAction.modifierFlags,
            buttonNumber: navigationAction.buttonNumber,
            hasRecentMiddleClickIntent: CmuxWebView.hasRecentMiddleClickIntent(for: webView)
        )

        // C11H-377, C11-725: the same rule as a panel, for a nested popup and
        // for a link opened in the opener's workspace alike: only right after
        // the operator's own input on this popup while it is on screen.
        let sourceHost = navigationAction.sourceFrame.securityOrigin.host
        guard let controller, controller.pageMayOpenWindow(sourceHost: sourceHost.isEmpty ? nil : sourceHost) else {
            return nil
        }

        // C11-754: as in the panel, another server's address never gets a popup that shares the sign-in.
        if isScriptedPopup, navigationAction.request.url.map(controller.leavesOperatorOnlyServer) != true {
            return controller.createNestedPopup(
                configuration: configuration,
                windowFeatures: windowFeatures
            )
        }

        if let url = navigationAction.request.url,
           browserNewPanelRequestAllowed(url, initiatedBy: navigationAction) {
            controller.openInOpenerPanel(url)
        }
        return nil
    }

    // MARK: - JS Dialogs (parity with main browser)

    private func javaScriptDialogTitle(for webView: WKWebView) -> String {
        if let absolute = webView.url?.absoluteString, !absolute.isEmpty {
            return String(localized: "browser.dialog.pageSaysAt", defaultValue: "The page at \(absolute) says:")
        }
        return String(localized: "browser.dialog.pageSays", defaultValue: "This page says:")
    }

    private func presentDialog(
        _ alert: NSAlert,
        for webView: WKWebView,
        completion: @escaping (NSApplication.ModalResponse) -> Void
    ) {
        // Same rule as the main browser (C11H-377): the shared gate decides,
        // and presents only as a sheet. A popup JS dialog must never spin an
        // app-modal run loop on the main thread.
        guard let controller else {
            completion(.alertSecondButtonReturn)
            return
        }
        controller.dialogGate.request(
            for: webView,
            safeDefault: .alertSecondButtonReturn,
            lastOperatorInput: controller.lastOperatorInputAt,
            present: { [weak webView] done in
                browserPresentModalAlert(alert, preferredWindow: webView?.window, safeDefaultResponse: .alertSecondButtonReturn,
                                         reasonForLog: "popup javascript dialog", completion: done)
            },
            completion: completion
        )
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = javaScriptDialogTitle(for: webView)
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))
        presentDialog(alert, for: webView) { _ in completionHandler() }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = javaScriptDialogTitle(for: webView)
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        presentDialog(alert, for: webView) { response in
            completionHandler(response == .alertFirstButtonReturn)
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = javaScriptDialogTitle(for: webView)
        alert.informativeText = prompt
        alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = defaultText ?? ""
        alert.accessoryView = field

        presentDialog(alert, for: webView) { response in
            if response == .alertFirstButtonReturn {
                completionHandler(field.stringValue)
            } else {
                completionHandler(nil)
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        runOpenPanelWith parameters: WKOpenPanelParameters,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping ([URL]?) -> Void
    ) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        panel.begin { result in
            completionHandler(result == .OK ? panel.urls : nil)
        }
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        decisionHandler(.prompt)
    }
}

// MARK: - PopupNavigationDelegate

class PopupNavigationDelegate: NSObject, WKNavigationDelegate {
    weak var controller: BrowserPopupWindowController?
    var downloadDelegate: WKDownloadDelegate?

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        // C11-725: a link aimed at a new window opens in the opener's
        // workspace only after the operator's own input on this popup;
        // checked before the insecure-HTTP prompt. App links and c11 links
        // keep their own handling below.
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url,
           !PanelLinkTarget.usesScheme(url), !browserShouldOpenURLExternally(url) {
            let sourceHost = navigationAction.sourceFrame.securityOrigin.host
            guard controller?.pageMayOpenWindow(sourceHost: sourceHost.isEmpty ? nil : sourceHost) == true else {
                decisionHandler(.cancel)
                return
            }
        }
        decidePolicy(
            for: navigationAction.request.url,
            isMainFrame: navigationAction.targetFrame?.isMainFrame != false,
            in: webView,
            origin: BrowserExternalOpenOrigin(navigationAction: navigationAction, in: webView),
            userClick: navigationAction.navigationType == .linkActivated,
            decisionHandler: decisionHandler
        )
    }

    // Also permits a behavioral test without fabricating a WKNavigationAction.
    func decidePolicy(
        for url: URL?,
        isMainFrame: Bool,
        in webView: WKWebView,
        origin: BrowserExternalOpenOrigin? = nil,
        userClick: Bool = false,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let url, PanelLinkTarget.usesScheme(url) {
            PanelLinkActivation.log(target: url.absoluteString, origin: webView.url?.absoluteString ?? "",
                                    activation: "refused", result: "popup_navigation_cancelled")
            decisionHandler(.cancel)
            return
        }
        // External URL schemes → ask the operator (C11-510), from any frame,
        // so a subframe app link is never allowed through to WebKit. With no
        // controller there is nobody to ask, so nothing opens.
        if let url, browserShouldOpenURLExternally(url) {
            controller?.requestExternalOpen(
                url,
                origin: origin ?? BrowserExternalOpenOrigin(pageURL: webView.url),
                userClick: userClick
            )
            decisionHandler(.cancel)
            return
        }

        // Only guard main-frame navigations
        guard isMainFrame else {
            decisionHandler(.allow)
            return
        }

        guard let url else {
            decisionHandler(.allow)
            return
        }

        // Insecure HTTP → show same prompt as main browser
        if browserShouldBlockInsecureHTTPURL(url) {
            #if DEBUG
            dlog("popup.nav.insecureHTTP url=\(url.absoluteString)")
            #endif
            guard let controller else {
                decisionHandler(.cancel)
                return
            }
            controller.presentInsecureHTTPAlert(for: url, in: webView, decisionHandler: decisionHandler)
            return
        }

        decisionHandler(.allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if !navigationResponse.isForMainFrame {
            decisionHandler(.allow)
            return
        }

        if let scheme = navigationResponse.response.url?.scheme?.lowercased(),
           scheme != "http", scheme != "https" {
            decisionHandler(.allow)
            return
        }

        if let response = navigationResponse.response as? HTTPURLResponse {
            let contentDisposition = response.value(forHTTPHeaderField: "Content-Disposition") ?? ""
            if contentDisposition.lowercased().hasPrefix("attachment") {
                decisionHandler(decideDownload(webView, responseURL: navigationResponse.response.url))
                return
            }
        }

        if !navigationResponse.canShowMIMEType {
            decisionHandler(decideDownload(webView, responseURL: navigationResponse.response.url))
            return
        }

        decisionHandler(.allow)
    }

    /// C11H-377: a popup downloads only after the operator's input on it.
    /// Popups come only from ordinary panels; no show viewer opens one.
    private func decideDownload(_ webView: WKWebView, responseURL: URL?) -> WKNavigationResponsePolicy {
        let decision = BrowserDownloadPolicy.decide(isShowViewer: false, lastActivation: controller?.lastOperatorInputAt)
        guard decision != .allow else { return .download }
        if let text = BrowserDownloadPolicy.notice(for: decision, host: responseURL?.host ?? webView.url?.host) {
            controller?.showPageGuardNotice(text)
        }
        return .cancel
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        // Parity with main browser: performDefaultHandling enables system keychain
        // lookups, MDM client certs, and SSO extensions (e.g. Microsoft Entra ID).
        completionHandler(.performDefaultHandling, nil)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        #if DEBUG
        dlog("popup.download.didBecome source=navigationAction")
        #endif
        download.delegate = downloadDelegate
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        #if DEBUG
        dlog("popup.download.didBecome source=navigationResponse")
        #endif
        download.delegate = downloadDelegate
    }
}
