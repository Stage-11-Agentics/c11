import AppKit
import Bonsplit
import WebKit
import OSLog

enum PanelLinkTarget: Equatable {
    case panel(UUID)
    case workspace(UUID)

    static func isLink(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return PanelLinkFormat.acceptedSchemes.contains { text.hasPrefix("\($0)://") }
    }

    static func usesScheme(_ url: URL) -> Bool {
        url.scheme.map { PanelLinkFormat.acceptedSchemes.contains($0.lowercased()) } ?? false
    }

    /// Consume malformed scheme URLs too: Foundation may reject their spelling,
    /// but they must never fall through to Ghostty's external opener.
    static func usesScheme(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: text), usesScheme(url) { return true }
        return PanelLinkFormat.acceptedScheme(prefixOf: text) != nil
    }

    init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Parse the wire spelling, not a normalized URL path: escaped path
        // components, shorthand refs, extra segments and authority decorations
        // are not aliases for a native target.
        guard text.utf8.count <= 128,
              let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), PanelLinkFormat.acceptedSchemes.contains(scheme),
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil, components.fragment == nil,
              let host = components.host?.lowercased(),
              components.percentEncodedPath == components.path,
              components.path.count == 37, components.path.first == "/",
              let id = UUID(uuidString: String(components.path.dropFirst())),
              text.lowercased() == "\(scheme)://\(host)/\(id.uuidString.lowercased())" else { return nil }
        switch host {
        case "panel": self = .panel(id)
        case "workspace": self = .workspace(id)
        default: return nil
        }
    }
}

enum PanelLinkNotice {
    case invalid, unavailable, destinationChanged, localOnly, activation, terminalActivation
    /// C11H-247: a `c11-show:` address typed or picked anywhere but its own viewer.
    case showAddress

    /// The notice for a refused terminal Cmd-click. A click on a window that is
    /// not key, or on a hidden view, says nothing about the target, which may
    /// be live; it shows no notice, and the refusal is still logged.
    static func forTerminalRefusal(_ reason: String) -> PanelLinkNotice? {
        reason == "window_not_key" || reason == "view_hidden" ? nil : .terminalActivation
    }

    var text: String {
        switch self {
        case .invalid:
            return String(localized: "panelLink.notice.invalid", defaultValue: "That c11 link is invalid. Use a panel or workspace UUID.")
        case .unavailable:
            return String(localized: "panelLink.notice.unavailable", defaultValue: "That panel or workspace is no longer available.")
        case .destinationChanged:
            return String(localized: "panelLink.notice.destinationChanged", defaultValue: "That destination moved to another workspace. Click the link again to confirm it.")
        case .localOnly:
            return String(localized: "panelLink.notice.localOnly", defaultValue: "Panel links work only from local files and localhost pages.")
        case .activation:
            return String(localized: "panelLink.notice.activation", defaultValue: "Open c11 links by clicking them or pressing Return in a local page.")
        case .terminalActivation:
            return String(localized: "panelLink.notice.terminalActivation", defaultValue: "Command-click a c11 link to open its panel or workspace.")
        case .showAddress:
            return String(localized: "show.address.refused",
                          defaultValue: "A c11-show address opens only in the viewer that shows it. Nothing was searched.")
        }
    }
}

enum PanelLinkOriginPolicy {
    static func allows(scheme: String, host: String, isMainFrame: Bool) -> Bool {
        guard isMainFrame else { return false }
        switch scheme.lowercased() {
        case "file": return true
        case "http", "https":
            return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
        default: return false
        }
    }

    /// C11-735: a web origin the operator listed in Settings. Only a main
    /// frame whose security origin is exactly a listed `https://host[:port]`,
    /// showing a page of that same origin (so a listed page that redirected
    /// elsewhere no longer counts). An empty list admits nothing.
    static func allowsListed(scheme: String, host: String, port: Int, pageURL: URL?,
                             isMainFrame: Bool, listed: Set<String>) -> Bool {
        guard isMainFrame, scheme.lowercased() == "https",
              let key = BrowserExternalOpenOrigin(scheme: scheme, host: host, port: port).allowKey,
              listed.contains(key) else { return false }
        return BrowserExternalOpenOrigin(pageURL: pageURL).allowKey == key
    }
}

/// C11-735: the web origins whose top-level pages may open panel links, one
/// `https://host[:port]` per line, edited in Settings > Browser. Empty by
/// default. A line that is not exactly an https origin never matches.
enum PanelLinkOriginSettings {
    static let key = "browserPanelLinkOrigins"

    /// The canonical origin a line names (lowercase, default port dropped),
    /// or nil when it is anything but `https://host[:port]`: no other scheme,
    /// path, user, query, fragment or wildcard.
    static func canonicalOrigin(_ line: String) -> String? {
        let text = line.trimmingCharacters(in: .whitespaces).lowercased()
        guard text.hasPrefix("https://"), !text.contains("*"),
              let components = URLComponents(string: text),
              components.scheme == "https",
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/",
              var host = components.encodedHost else { return nil }
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        guard isHost(host) else { return nil }
        if let port = components.port, !(1...65535).contains(port) { return nil }
        return BrowserExternalOpenOrigin(scheme: "https", host: host, port: components.port).allowKey
    }

    static func origins(rawValue: String?) -> [String] {
        var seen = Set<String>()
        return (rawValue ?? "").split(whereSeparator: \.isNewline).compactMap { line in
            guard let origin = canonicalOrigin(String(line)) else { return nil }
            return seen.insert(origin).inserted ? origin : nil
        }
    }

    static func listedOrigins(defaults: UserDefaults = .standard) -> Set<String> {
        Set(origins(rawValue: defaults.string(forKey: key)))
    }

    /// A host spelled the way WebKit reports it, so a line can match: a DNS
    /// name of ASCII letters, digits and hyphens (Unicode names arrive here
    /// IDNA-encoded), a dotted-quad IPv4 address, or a bracketed IPv6 address
    /// in its compressed form. Other spellings of a number (`0x7f.1`,
    /// `2130706433`, `[2001:0db8::1]`) are refused rather than never matching.
    private static func isHost(_ host: String) -> Bool {
        guard !host.isEmpty else { return false }
        if host.hasPrefix("[") {
            guard host.hasSuffix("]") else { return false }
            let inner = String(host.dropFirst().dropLast())
            guard !inner.contains(".") else { return false }
            var address = in6_addr()
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_pton(AF_INET6, inner, &address) == 1,
                  inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return false }
            return String(cString: buffer) == inner
        }
        guard host.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-.").contains($0) })
        else { return false }
        var labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.count > 1, labels.last?.isEmpty == true { labels.removeLast() } // a trailing dot is its own origin
        guard !labels.contains(where: \.isEmpty), let last = labels.last else { return false }
        // A host ending in a number is an IPv4 address to WebKit: only the
        // canonical dotted quad is written the way WebKit reports it.
        let endsInNumber = last.allSatisfy(\.isNumber) || last.hasPrefix("0x")
        guard endsInNumber else { return true }
        return labels.count == 4 && host.last != "." && labels.allSatisfy { label in
            guard label.allSatisfy(\.isASCII), label.allSatisfy(\.isNumber), let value = Int(label), value <= 255 else { return false }
            return String(value) == label
        }
    }
}

/// The Settings editor for the panel-link origin list: the operator edits a
/// draft, and nothing reaches UserDefaults until Save. Save refuses while a
/// line can never match, so a typo is reported instead of silently ignored.
/// The editor shows, and Save writes, each origin in the form it is matched
/// in (lowercase, punycode, no default port), so a look-alike Unicode line
/// reads as the `xn--` host it really names.
struct PanelLinkOriginsDraft: Equatable {
    struct InvalidLine: Equatable {
        /// 1-based, as the editor shows it.
        let number: Int
        let text: String
    }

    var text: String
    private(set) var saved: String

    init(saved: String) {
        let shown = Self.canonical(saved)
        self.text = shown
        self.saved = shown
    }

    var hasUnsavedChanges: Bool { text != saved }

    var invalidLine: InvalidLine? { Self.firstInvalidLine(in: text) }

    static func canonical(_ raw: String) -> String {
        PanelLinkOriginSettings.origins(rawValue: raw).joined(separator: "\n")
    }

    var canSave: Bool { hasUnsavedChanges && invalidLine == nil }

    /// The stored value changed outside the editor (an agent's `defaults
    /// write`): follow it unless the operator has unsaved edits.
    mutating func storedValueChanged(to value: String) {
        let shown = Self.canonical(value)
        if !hasUnsavedChanges { text = shown }
        saved = shown
    }

    /// Closing Settings abandons unsaved edits, as the other allowlists do.
    @MainActor
    mutating func settingsWindowWillClose(_ notification: Notification, stored: String) {
        guard (notification.object as? NSUserInterfaceItemIdentification)?.identifier?.rawValue
                == BrowserExternalSchemeAllowlistDraft.settingsWindowIdentifier else { return }
        self = PanelLinkOriginsDraft(saved: stored)
    }

    @discardableResult
    mutating func save(to defaults: UserDefaults = .standard) -> Bool {
        guard invalidLine == nil else { return false }
        let canonical = Self.canonical(text)
        defaults.set(canonical, forKey: PanelLinkOriginSettings.key)
        text = canonical
        saved = canonical
        return true
    }

    static func firstInvalidLine(in text: String) -> InvalidLine? {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if PanelLinkOriginSettings.canonicalOrigin(trimmed) == nil {
                return InvalidLine(number: index + 1, text: trimmed)
            }
        }
        return nil
    }
}

/// C11-735: everything one web-view panel-link click is judged on, read once
/// by the isolated-world handler. `verdict` is the whole decision: the native
/// input policy first (a subframe, synthetic event or stale input is refused
/// there), then the page's origin.
struct PanelLinkWebClick {
    enum Verdict: Equatable {
        /// The input policy refused the click, with its log reason.
        case refused(String)
        /// A real click on a page whose origin may not open panel links.
        case originRefused(PanelLinkNativeIntent.Kind)
        case admitted(PanelLinkNativeIntent.Kind)
    }

    var policy: PanelLinkActivationPolicy
    var kind: PanelLinkNativeIntent.Kind?
    var intent: PanelLinkNativeIntent?
    var point: CGPoint?
    var now: TimeInterval
    var originScheme: String
    var originHost: String
    var originPort: Int
    var pageURL: URL?

    func verdict(isMarkdownRenderer: Bool, refusesPanelLinks: Bool, listedOrigins: Set<String>) -> Verdict {
        if let reason = policy.refusalReason(kind: kind, intent: intent, point: point, now: now) {
            return .refused(reason)
        }
        guard let kind else { return .refused("invalid_activation_kind") }
        let admitted = PanelLinkActivation.admits(
            isMarkdownRenderer: isMarkdownRenderer, refusesPanelLinks: refusesPanelLinks,
            pageURL: pageURL, originScheme: originScheme, originHost: originHost, originPort: originPort,
            isMainFrame: policy.isMainFrame, listedOrigins: listedOrigins)
        return admitted ? .admitted(kind) : .originRefused(kind)
    }
}

extension PanelLinkWebClick {
    /// The handler's reading of a real frame: the origin exactly as WebKit
    /// reports it (a default port is 0), and the page the web view shows.
    @MainActor
    init(policy: PanelLinkActivationPolicy, kind: PanelLinkNativeIntent.Kind?, intent: PanelLinkNativeIntent?,
         point: CGPoint?, now: TimeInterval, frame: WKFrameInfo, pageURL: URL?) {
        let origin = frame.securityOrigin
        self.init(policy: policy, kind: kind, intent: intent, point: point, now: now,
                  originScheme: origin.protocol, originHost: origin.host, originPort: origin.port, pageURL: pageURL)
    }
}

/// One native input can match one trusted link event in this web view. The
/// isolated-world listener supplies the exact link; a recent input alone is
/// never authority to navigate.
struct PanelLinkNativeIntent {
    enum Kind: String { case pointer, keyboard }
    let kind: Kind
    let uptime: TimeInterval
    let point: CGPoint?
    /// AppKit's count for a mouse-up: 2 for a double-click's second click.
    var clickCount = 1

    func matches(kind: Kind, point: CGPoint?, now: TimeInterval) -> Bool {
        refusalReason(kind: kind, point: point, now: now) == nil
    }

    func refusalReason(kind: Kind, point: CGPoint?, now: TimeInterval) -> String? {
        guard self.kind == kind else { return "input_kind_mismatch" }
        guard now >= uptime, now - uptime <= 1 else { return "input_expired" }
        if kind == .pointer {
            guard let expected = self.point, let point else { return "input_point_missing" }
            guard abs(expected.x - point.x) <= 2 && abs(expected.y - point.y) <= 2 else { return "input_point_mismatch" }
        }
        return nil
    }
}

struct PanelLinkActivationPolicy {
    var trusted: Bool
    var supported: Bool
    var isMainFrame: Bool
    var isSocketCommand: Bool
    var isKeyWindow: Bool
    var isVisible: Bool
    var sameDocument: Bool

    func refusalReason(kind: PanelLinkNativeIntent.Kind?, intent: PanelLinkNativeIntent?, point: CGPoint?, now: TimeInterval) -> String? {
        guard trusted else { return "untrusted_event" }
        guard isMainFrame else { return "subframe" }
        guard !isSocketCommand else { return "socket_command" }
        guard isKeyWindow else { return "window_not_key" }
        guard isVisible else { return "view_hidden" }
        guard sameDocument else { return "document_changed" }
        guard supported else { return "unsupported_activation" }
        guard let kind else { return "invalid_activation_kind" }
        guard let intent else { return "missing_native_input" }
        return intent.refusalReason(kind: kind, point: point, now: now)
    }
}

/// This handler exists only in its own content world. Browser automation runs
/// in .page and cannot invoke it or replace its Event/Element prototypes.
@MainActor
final class PanelLinkActivation: NSObject, WKScriptMessageHandler {
    static let world = WKContentWorld.world(name: "c11.panel-links")
    static let handlerName = "c11PanelLink"
    private static let logger = Logger(subsystem: "com.stage11.c11", category: "panel_link")
    private weak var webView: WKWebView?
    private var nativeIntent: PanelLinkNativeIntent?
    private var nativeDocumentURL: URL?
    private let noticePresenter = PanelLinkNoticePresenter()
    /// Only the bundled markdown renderer sets this, never browser content.
    private let isMarkdownRenderer: Bool
    /// C11-719, C11-739: a viewer of a linked machine's show, markdown or
    /// browser, opens no panel link.
    let refusesPanelLinks: Bool

    static func installScript(in configuration: WKWebViewConfiguration) {
        configuration.userContentController.addUserScript(WKUserScript(
            source: script, injectionTime: .atDocumentStart,
            forMainFrameOnly: false, in: world
        ))
    }

    init(webView: WKWebView, isMarkdownRenderer: Bool = false, refusesPanelLinks: Bool = false) {
        self.webView = webView
        self.isMarkdownRenderer = isMarkdownRenderer
        self.refusesPanelLinks = refusesPanelLinks
        super.init()
        AnswerLinkKeyWindow.startWatching()
        webView.configuration.userContentController.add(self, contentWorld: Self.world, name: Self.handlerName)
    }

    func record(_ event: NSEvent) {
        nativeIntent = nil
        guard event.type == .leftMouseUp ||
                (event.type == .keyDown && (event.keyCode == 36 || event.keyCode == 76)) else { return }
        guard let webView, SocketCommandContext.current == nil else { return }
        nativeDocumentURL = webView.url
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard modifiers.isEmpty else { return }
        switch event.type {
        case .leftMouseUp:
            // Like cssViewportPoint, this assumes no content insets or pinch magnification.
            let p = webView.convert(event.locationInWindow, from: nil)
            let zoom = webView.pageZoom > 0 ? webView.pageZoom : 1
            let point = CGPoint(x: p.x / zoom, y: (webView.isFlipped ? p.y : webView.bounds.height - p.y) / zoom)
            nativeIntent = PanelLinkNativeIntent(kind: .pointer, uptime: ProcessInfo.processInfo.systemUptime, point: point,
                                                 clickCount: event.clickCount)
        case .keyDown where event.keyCode == 36 || event.keyCode == 76:
            nativeIntent = PanelLinkNativeIntent(kind: .keyboard, uptime: ProcessInfo.processInfo.systemUptime, point: nil)
        default: break
        }
    }

    func invalidate() {
        nativeIntent = nil
        nativeDocumentURL = nil
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let webView, message.webView === webView,
              let body = message.body as? [String: Any],
              let href = body["href"] as? String,
              href.utf8.count <= AnswerLink.maximumHrefBytes || AnswerLink.claims(href) else { return }
        let origin = message.frameInfo.securityOrigin
        let source = "\(origin.protocol)://\(origin.host):\(origin.port)"
        let policy = PanelLinkActivationPolicy(
            trusted: body["trusted"] as? Bool == true,
            supported: body["supported"] as? Bool == true,
            isMainFrame: message.frameInfo.isMainFrame,
            isSocketCommand: SocketCommandContext.current != nil,
            isKeyWindow: webView.window?.isKeyWindow == true,
            isVisible: !webView.isHiddenOrHasHiddenAncestor,
            sameDocument: nativeDocumentURL == webView.url && message.frameInfo.request.url == webView.url
        )
        let intent = nativeIntent
        // A page-world synthetic click must not consume a real input in flight.
        if policy.trusted { nativeIntent = nil }
        let kind = (body["kind"] as? String).flatMap(PanelLinkNativeIntent.Kind.init(rawValue:))
        let point = (body["x"] as? Double).flatMap { x in
            (body["y"] as? Double).map { CGPoint(x: x, y: $0) }
        }
        let click = PanelLinkWebClick(
            policy: policy, kind: kind, intent: intent, point: point,
            now: ProcessInfo.processInfo.systemUptime, frame: message.frameInfo, pageURL: webView.url
        )
        if AnswerLink.claims(href) {
            answer(href, click: click, press: AnswerLinkPress(body, windowKeyFor: AnswerLinkKeyWindow.keyFor(webView.window)), origin: source)
            return
        }
        let activation: String
        switch click.verdict(isMarkdownRenderer: isMarkdownRenderer, refusesPanelLinks: refusesPanelLinks,
                             listedOrigins: isMarkdownRenderer ? [] : PanelLinkOriginSettings.listedOrigins()) {
        case .refused(let reason):
            if policy.trusted { showNotice(.activation) }
            Self.log(target: href, origin: source, activation: "refused", result: reason)
            return
        case .originRefused(let kind):
            showNotice(.localOnly)
            Self.log(target: href, origin: source, activation: "native_\(kind.rawValue)", result: "origin_refused")
            return
        case .admitted(let kind):
            activation = "native_\(kind.rawValue)"
        }
        guard let target = PanelLinkTarget(href) else {
            showNotice(.invalid)
            Self.log(target: href, origin: source, activation: activation, result: "invalid_target")
            return
        }
        let opened = AppDelegate.shared?.openPanelLink(target) == true
        if !opened { showNotice(.unavailable) }
        Self.log(target: href, origin: source, activation: activation, result: opened ? "opened" : "unavailable")
    }

    /// C11-798: a press on a `c11://answer/…` link. The answer's text stays out of the log.
    private func answer(_ href: String, click: PanelLinkWebClick, press: AnswerLinkPress, origin: String) {
        guard CapabilityFeatures.current.supports(.answerLinks) else { return }
        func log(_ activation: String, _ result: String) {
            Self.log(target: href, origin: origin, activation: activation, result: result)
        }
        switch click.answerVerdict(isMarkdownRenderer: isMarkdownRenderer, refusesPanelLinks: refusesPanelLinks,
                                   press: press, settleInterval: max(0.5, NSEvent.doubleClickInterval)) {
        case .refused(let reason):
            // A double-click's second click leaves the first one's receipt up.
            let settling = (try? AnswerLink.parse(href).get()).map { AnswerLinkDelivery.isSettling($0.panelID) } == true
            if click.policy.trusted, !settling {
                let notice: AnswerLinkNotice = reason == "page_just_appeared" ? .pageJustAppeared : .activation
                showText(notice.message, sticky: false)
            }
            log("refused", reason)
        case .originRefused(let kind):
            showText(AnswerLinkNotice.localOnly.message, sticky: false)
            log("native_\(kind.rawValue)", "origin_refused")
        case .admitted(let kind):
            let activation = "native_\(kind.rawValue)"
            guard !AnswerLink.isDownloadedFile(click.pageURL) else {
                showText(AnswerLinkNotice.downloaded.message, sticky: false)
                log(activation, "downloaded_file")
                return
            }
            switch AnswerLink.parse(href) {
            case .failure(let failure):
                showText(AnswerLinkNotice(failure).message, sticky: false)
                log(activation, "invalid_answer_\(failure)")
            case .success(let link):
                let target = href
                AnswerLinkDelivery.press(link, notice: { [weak self] in self?.showText($0, sticky: $1) }, log: {
                    Self.log(target: target, origin: origin, activation: activation, result: "answer_\($0)")
                })
            }
        }
    }

    /// Whether the page now in this web view may open a panel link: the
    /// bundled markdown renderer's own page, a local file or localhost page,
    /// or (C11-735) a page of an https origin the operator listed in
    /// Settings. Never in a viewer of a linked machine's show (C11-719, C11-739).
    func admitsLink(pageURL: URL?, originScheme: String, originHost: String, originPort: Int = 0,
                    listedOrigins: Set<String> = []) -> Bool {
        Self.admits(isMarkdownRenderer: isMarkdownRenderer, refusesPanelLinks: refusesPanelLinks,
                    pageURL: pageURL, originScheme: originScheme, originHost: originHost, originPort: originPort,
                    isMainFrame: true, listedOrigins: listedOrigins)
    }

    nonisolated static func admits(isMarkdownRenderer: Bool, refusesPanelLinks: Bool, pageURL: URL?,
                                   originScheme: String, originHost: String, originPort: Int,
                                   isMainFrame: Bool, listedOrigins: Set<String>) -> Bool {
        if isMarkdownRenderer { return isMainFrame && !refusesPanelLinks && pageURL == MarkdownAssetPolicy.entryURL }
        // C11-739: a linked machine's browser viewer, whatever its page's origin.
        if refusesPanelLinks { return false }
        return PanelLinkOriginPolicy.allows(scheme: originScheme, host: originHost, isMainFrame: isMainFrame)
            || PanelLinkOriginPolicy.allowsListed(scheme: originScheme, host: originHost, port: originPort,
                                                  pageURL: pageURL, isMainFrame: isMainFrame, listed: listedOrigins)
    }

    func showNotice(_ notice: PanelLinkNotice) {
        guard let webView else { return }
        noticePresenter.show(notice, in: webView)
    }

    /// C11H-247: a notice that stays until the operator clicks it.
    func showText(_ text: String, sticky: Bool) {
        guard let webView else { return }
        noticePresenter.show(text: text, in: webView, sticky: sticky)
    }

    static func log(target: String, origin: String, activation: String, result: String) {
        // JSON string encoding keeps hostile URLs on one structured log line.
        let data = try? JSONSerialization.data(withJSONObject: [
            "target": loggedTarget(target), "origin": origin,
            "activation": activation, "result": result
        ], options: [.sortedKeys])
        let line = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        logger.info("panel_link \(line, privacy: .public)")
        #if DEBUG
        dlog("panel_link \(line)")
        #endif
    }

    /// C11-798: an answer link's query is what the operator said, so a log
    /// names only its panel, whichever route refused it.
    nonisolated static func loggedTarget(_ target: String) -> String {
        let kept = AnswerLink.claims(target) ? target.prefix { $0 != "?" } : target[...]
        return String(kept.prefix(1024))
    }

    private static let script = #"""
    (() => {
      let shownAt = performance.now();
      window.addEventListener('pageshow', () => { shownAt = performance.now(); }, true);
      const activate = event => {
        const keyboard = event.type === 'keydown';
        if (keyboard && (event.key !== 'Enter' || event.repeat)) return;
        const anchor = event.composedPath().find(node => node instanceof Element && node.matches('a[href]'));
        if (!anchor) return;
        const href = anchor.getAttribute('href') || '';
        if (!/^\s*c11?:\/\//i.test(href)) return;
        event.preventDefault();
        event.stopImmediatePropagation();
        // This value is read from the isolated world's native Event prototype,
        // never a page-world property or an assertion supplied by page code.
        const target = (anchor.getAttribute('target') || '').toLowerCase();
        window.webkit.messageHandlers.c11PanelLink.postMessage({
          href, trusted: event.isTrusted, kind: keyboard || event.detail === 0 ? 'keyboard' : 'pointer',
          keydownOnLink: keyboard && event.composedPath()[0] === anchor, pageAge: performance.now() - shownAt,
          x: event.clientX, y: event.clientY,
          supported: (keyboard || event.button === 0) && !event.metaKey && !event.ctrlKey &&
            !event.altKey && !event.shiftKey && (!target || target === '_self')
        });
      };
      window.addEventListener('click', activate, true);
      window.addEventListener('auxclick', activate, true);
      window.addEventListener('keydown', activate, true);
    })();
    """#
}

/// One non-modal notice implementation for web and portal-hosted terminals.
@MainActor
final class PanelLinkNoticePresenter: NSObject {
    private var noticeView: NSView?

    /// Takes the clicks that land on it: a plain view hands them to its
    /// superview, the page beneath, which could hold a link there.
    private final class Card: NSVisualEffectView {
        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {}
    }

    func show(_ notice: PanelLinkNotice, in host: NSView) {
        show(text: notice.text, in: host)
    }

    func show(text: String, in host: NSView, sticky: Bool = false) {
        noticeView?.removeFromSuperview()
        let card = Card()
        card.material = .popover
        card.blendingMode = .withinWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.separatorColor.cgColor
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: 13)
        label.textColor = .labelColor
        label.setAccessibilityIdentifier("c11.panel-link.notice")
        card.addSubview(label)
        host.addSubview(card, positioned: .above, relativeTo: nil)
        card.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 12),
            card.trailingAnchor.constraint(lessThanOrEqualTo: host.trailingAnchor, constant: -12),
            card.topAnchor.constraint(equalTo: host.topAnchor, constant: 12),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
            label.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10)
        ])
        noticeView = card
        if sticky {
            card.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(dismissSticky(_:))))
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak card] in
            guard let self, let card, self.noticeView === card else { return }
            card.removeFromSuperview()
            self.noticeView = nil
        }
    }


    @objc private func dismissSticky(_ sender: NSClickGestureRecognizer) {
        guard let card = sender.view, noticeView === card else { return }
        card.removeFromSuperview()
        noticeView = nil
    }
}

struct TerminalPanelLinkPolicy {
    /// A real mouse-up: Cmd-click through Ghostty, a click c11 took on a c11
    /// link while the program held the mouse, or a plain click c11 held on
    /// one while it did not. Never synthesized input.
    var isNativeClick: Bool
    var isSocketCommand: Bool
    var isKeyWindow: Bool
    var isVisible: Bool

    var refusalReason: String? {
        if isSocketCommand { return "socket_command" }
        if !isNativeClick { return "missing_native_input" }
        if !isKeyWindow { return "window_not_key" }
        if !isVisible { return "view_hidden" }
        return nil
    }
}

/// A click on a c11 link while the program in the terminal holds the mouse
/// (C11H-325). Ghostty resolves links only while it is not reporting the
/// mouse, so c11 reads the cell's OSC 8 target itself. A plain click or a
/// Cmd-click on a c11 link is held back from the program: released on the
/// same link, it navigates; dragged past the threshold, or released off the
/// link, the press is replayed to the program, so a selection still starts
/// where the operator pressed. Every other click, an https link included,
/// goes to the program untouched. Without capture, Ghostty's own Cmd-click
/// path handles links, and c11 holds a plain click the same way (C11H-427).
/// `PanelLinkPress.begin` decides which applies.
struct CapturedPanelLinkClick: Equatable {
    let href: String
    /// The press, in view coordinates, for the replay.
    let origin: CGPoint

    /// Movement, in points, past which a held press becomes a drag.
    static let dragThreshold: CGFloat = 3

    /// Plain or Cmd. Shift stays Ghostty's (it lifts the program's grab and
    /// already resolves Shift+Cmd links); Option and Control are the program's.
    static func takesModifiers(_ modifiers: NSEvent.ModifierFlags) -> Bool {
        modifiers.intersection([.command, .control, .option, .shift]).isSubset(of: .command)
    }

    /// Cmd alone shows the true-destination preview, as without capture.
    static func previewsWith(_ modifiers: NSEvent.ModifierFlags) -> Bool {
        modifiers.intersection([.command, .control, .option, .shift]) == .command
    }

    /// During a drag: true once the pointer is far enough from the press that
    /// the program should have it (replay the press, then follow the drag).
    func becomesDrag(at point: CGPoint) -> Bool {
        hypot(point.x - origin.x, point.y - origin.y) >= Self.dragThreshold
    }

    /// At mouse-up: the link to hand to the native-input policy, or nil when
    /// the release left the link (the held click then goes to the program).
    func finish(hrefAtPointer: () -> String?) -> String? {
        hrefAtPointer() == href ? href : nil
    }
}

/// What c11 does with a left press in a terminal: hold it on a c11 link while
/// the program has the mouse (C11H-325), hold a plain click on one while it
/// does not (C11H-427), or leave it to Ghostty (nil), as every other press is.
///
/// A held plain click never reaches Ghostty while it is a navigation, so it
/// neither moves the shell's cursor (cursor-click-to-move) nor touches the
/// selection. Released on its link, it opens after Ghostty's repeat interval.
/// A drag of the threshold or more, a release off the link, or the next press
/// in the view within that interval replays it to Ghostty where it happened,
/// so drag, double-click and triple-click selection still start there.
enum PanelLinkPress: Equatable {
    case held(CapturedPanelLinkClick)
    case heldPlain(CapturedPanelLinkClick)

    /// The first press of a click sequence, by Ghostty's own count
    /// (TerminalClickSequence), with no Cmd (Ghostty's own link rule), no
    /// Shift (extend selection), no Option or Control. Caps Lock and Fn are
    /// ignored. AppKit's clickCount plays no part: Ghostty decides what is a
    /// double click, with its own interval.
    static func holdsPlain(modifiers: NSEvent.ModifierFlags, startsClickSequence: Bool) -> Bool {
        startsClickSequence && modifiers.intersection([.command, .control, .option, .shift]).isEmpty
    }

    /// The closures run only once the cheaper checks before them pass, so a
    /// press that neither case could take never reads the cell. (The view
    /// reads the capture once per press for the click mirror and passes it in.)
    ///
    /// C11-727: `plainClickFollows` is false for a terminal whose program
    /// runs on another machine. A c11 link printed there follows only on
    /// Cmd-click, which shows the true destination on hover first; a plain
    /// click goes to the program, or to Ghostty, like a click on text. It is
    /// asked only for a plain press on a c11 link.
    static func begin(modifiers: NSEvent.ModifierFlags,
                      startsClickSequence: Bool,
                      at origin: CGPoint,
                      mouseCaptured: () -> Bool,
                      hrefAtPointer: () -> String?,
                      plainClickFollows: () -> Bool) -> PanelLinkPress? {
        let mayHold = CapturedPanelLinkClick.takesModifiers(modifiers)
        let mayHoldPlain = holdsPlain(modifiers: modifiers, startsClickSequence: startsClickSequence)
        guard mayHold || mayHoldPlain else { return nil }
        let captured = mouseCaptured()
        guard captured ? mayHold : mayHoldPlain,
              let href = hrefAtPointer(), PanelLinkTarget.usesScheme(href) else { return nil }
        if !modifiers.contains(.command), !plainClickFollows() { return nil }
        let click = CapturedPanelLinkClick(href: href, origin: origin)
        return captured ? .held(click) : .heldPlain(click)
    }
}

/// Ghostty's left-click count as c11 mirrors it (C11H-427), so c11 knows
/// whether a press starts a click or continues a double or triple click.
/// Ghostty's own rule (Surface.zig, mouseButtonCallback): a press more than
/// one cell from the previous press, or later than the repeat interval after
/// it, restarts the count; a fourth press wraps to one. Times are when the
/// press is handled, as Ghostty times its callbacks; points are view points.
///
/// Where c11 can't see how Ghostty counts a press, it fails safe. A Shift
/// press (mouse-shift-capture, a program's XTSHIFTESCAPE, selection
/// extension) or a press while the mouse is captured (mouse-reporting) makes
/// the sequence uncertain: the next press within that press's interval and
/// distance never starts a held click, so it goes to Ghostty unchanged.
/// Outside that window the mirror starts fresh. The one cost: a plain click
/// on a link right after such a press needs Cmd-click or a fresh click.
struct TerminalClickSequence: Equatable {
    private(set) var lastPress: (time: TimeInterval, point: CGPoint)?
    private(set) var count = 0
    private(set) var isUncertain = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.count == rhs.count && lhs.isUncertain == rhs.isUncertain
            && lhs.lastPress?.time == rhs.lastPress?.time && lhs.lastPress?.point == rhs.lastPress?.point
    }

    /// Ghostty's effective `click-repeat-interval`: the configured value, or
    /// the system interval when it is unset (0), as Ghostty itself resolves it.
    static func repeatInterval(configuredMilliseconds: UInt32?, systemInterval: TimeInterval) -> TimeInterval {
        guard let configuredMilliseconds, configuredMilliseconds > 0 else { return systemInterval }
        return TimeInterval(configuredMilliseconds) / 1000
    }

    /// The count a press here would make, without recording it.
    func countAfterPress(at time: TimeInterval, point: CGPoint, interval: TimeInterval, cellWidth: CGFloat) -> Int {
        var count = self.count
        if count > 0, let last = lastPress {
            if hypot(point.x - last.point.x, point.y - last.point.y) > cellWidth { count = 0 }
            if time - last.time > interval { count = 0 }
        }
        count += 1
        return count > 3 ? 1 : count
    }

    /// Record a press; true when it starts a click sequence (count one) that
    /// c11 is sure of. A Shift or captured press, and any press within the
    /// window of an uncertain one, returns false and keeps the sequence
    /// uncertain.
    mutating func press(at time: TimeInterval, point: CGPoint, interval: TimeInterval, cellWidth: CGFloat,
                        shift: Bool = false, mouseCaptured: Bool = false) -> Bool {
        if isUncertain, let last = lastPress,
           time - last.time > interval || hypot(point.x - last.point.x, point.y - last.point.y) > cellWidth {
            isUncertain = false
            count = 0
        }
        if shift || mouseCaptured || isUncertain {
            isUncertain = true
            count = 0
            lastPress = (time, point)
            return false
        }
        count = countAfterPress(at: time, point: point, interval: interval, cellWidth: cellWidth)
        lastPress = (time, point)
        return count == 1
    }

    /// When a press arrives while a held plain click waits to open: replay
    /// that click to Ghostty first only if this press continues its sequence
    /// (Ghostty then counts the double or triple click) and no key came after
    /// its release. Otherwise it is dropped: Ghostty never sees it.
    static func replaysHeldClick(keyAfterRelease: Bool, pressContinuesIt: Bool) -> Bool {
        !keyAfterRelease && pressContinuesIt
    }
}

/// Whether a plain-click open that waited out the repeat interval is still
/// the operator's latest intent (C11H-427). Typing, or focus moving to
/// anything else, after the release cancels it.
struct PendingPanelLinkOpenIntent: Equatable {
    let releasedAt: Date

    func isCurrent(viewIsFirstResponder: Bool, lastKeyAt: Date?) -> Bool {
        guard viewIsFirstResponder else { return false }
        guard let lastKeyAt else { return true }
        return lastKeyAt <= releasedAt
    }
}

/// What the captured Cmd-hover last read under the pointer (C11H-325), so a
/// mouse move within the same cell's target skips the decode, the destination
/// lookup and the formatting. It compares raw OSC 8 bytes and the preview
/// state that read left behind: once the preview is cleared some other way,
/// the same target is read again.
struct CapturedPanelLinkHover: Equatable {
    let target: [UInt8]
    let shown: Bool

    func covers(_ bytes: UnsafeRawBufferPointer, previewShowing: Bool) -> Bool {
        previewShowing == shown && bytes.elementsEqual(target)
    }
}

/// A portal-layer preview that never intercepts terminal mouse events. The OSC
/// 8 label is untrusted and intentionally absent: titles come from live state.
@MainActor
final class TerminalPanelLinkPreview {
    private final class Card: NSVisualEffectView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private var card: NSView?
    private var displayedText: String?

    var isShowing: Bool { card != nil }

    func clear() {
        card?.removeFromSuperview()
        card = nil
        displayedText = nil
    }

    func show(_ href: String, in host: NSView) {
        guard PanelLinkTarget.usesScheme(href) else { clear(); return }
        let text = destinationText(href)
        guard text != displayedText || card?.superview !== host else { return }
        clear()
        let card = Card()
        card.material = .popover
        card.blendingMode = .withinWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 6
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.separatorColor.cgColor
        // Reserve one line for each destination component so a long panel
        // title cannot push the workspace or canonical URL out of the card.
        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 3
        for line in text.split(separator: "\n") {
            let label = NSTextField(labelWithString: String(line))
            label.font = .systemFont(ofSize: 12)
            label.textColor = .labelColor
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.setAccessibilityElement(false)
            rows.addArrangedSubview(label)
            label.widthAnchor.constraint(equalTo: rows.widthAnchor).isActive = true
        }
        card.setAccessibilityElement(true)
        card.setAccessibilityRole(.staticText)
        card.setAccessibilityValue(text)
        card.setAccessibilityIdentifier("c11.panel-link.preview")
        card.addSubview(rows)
        host.addSubview(card, positioned: .above, relativeTo: nil)
        card.translatesAutoresizingMaskIntoConstraints = false
        rows.translatesAutoresizingMaskIntoConstraints = false
        let preferredWidth = card.widthAnchor.constraint(equalToConstant: 480)
        preferredWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: 12),
            card.trailingAnchor.constraint(lessThanOrEqualTo: host.trailingAnchor, constant: -12),
            card.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -12),
            preferredWidth,
            rows.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 10),
            rows.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -10),
            rows.topAnchor.constraint(equalTo: card.topAnchor, constant: 8),
            rows.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8)
        ])
        self.card = card
        displayedText = text
    }

    private func destinationText(_ href: String) -> String {
        let wireText = PanelLinkFormat.sanitizedTitle(href)
        guard let target = PanelLinkTarget(href) else { return "\(PanelLinkNotice.invalid.text)\n\(wireText)" }
        let workspace: Workspace?
        let panelID: UUID?
        switch target {
        case .panel(let id):
            workspace = AppDelegate.shared?.workspaceContainingPanel(panelId: id)?.workspace
            panelID = id
        case .workspace(let id):
            workspace = AppDelegate.shared?.workspaceManagerFor(workspaceId: id)?.workspaces.first { $0.id == id }
            panelID = nil
        }
        guard let workspace else { return "\(PanelLinkNotice.unavailable.text)\n\(wireText)" }
        let workspaceTitle = PanelLinkFormat.sanitizedTitle(workspace.customTitle ?? workspace.title)
        let workspaceLine = String(localized: "panelLink.preview.workspace", defaultValue: "Workspace: \(workspaceTitle)")
        if let panelID {
            let title = PanelLinkFormat(kind: .panel, id: panelID,
                                       title: workspace.panelTitle(panelId: panelID) ?? "").title
            let panelLine = String(localized: "panelLink.preview.panel", defaultValue: "Panel: \(title)")
            return "\(panelLine)\n\(workspaceLine)\n\(PanelLinkFormat.url(kind: .panel, id: panelID))"
        }
        return "\(workspaceLine)\n\(PanelLinkFormat.url(kind: .workspace, id: workspace.id))"
    }
}

/// The identity shown to the operator, resolved from live native state only.
struct ExternalPanelLinkDestination: Equatable {
    let target: PanelLinkTarget
    let workspaceID: UUID
    let workspaceTitle: String
    let panelTitle: String?

    var url: String {
        switch target {
        case .panel(let id): return PanelLinkFormat.url(kind: .panel, id: id)
        case .workspace(let id): return PanelLinkFormat.url(kind: .workspace, id: id)
        }
    }
}

/// Cold startup holds one bounded URL until the initial graph exists. The
/// original deadline survives restore; no array or arbitrary payload is kept.
struct ExternalPanelLinkStartupHold {
    struct Held {
        let id = UUID()
        let href: String
        let expiresAt: TimeInterval
    }
    private(set) var pending: Held?

    mutating func capture(_ href: String, now: TimeInterval) -> Held? {
        guard pending == nil else { return nil }
        let held = Held(href: href.utf8.prefix(129).count <= 128 ? href : "c11:invalid", expiresAt: now + 60)
        pending = held
        return held
    }

    mutating func take(now: TimeInterval) -> Held? {
        defer { pending = nil }
        guard let pending, now < pending.expiresAt else { return nil }
        return pending
    }

    mutating func expire(id: UUID, now: TimeInterval) {
        guard pending?.id == id, let deadline = pending?.expiresAt, now >= deadline else { return }
        pending = nil
    }
}

/// One pending request, no queue. The UI and tests use this same admission and
/// decision path; a URL is data until an explicit confirmation consumes it.
@MainActor
final class ExternalPanelLinkRequest {
    struct Prompt {
        let id = UUID()
        let destination: ExternalPanelLinkDestination?
        let notice: PanelLinkNotice?
        let expiresAt: TimeInterval
        let armedAt: TimeInterval
    }

    private(set) var pending: Prompt?
    private var nextAdmission: TimeInterval = 0
    private let now: () -> TimeInterval
    private let armingDelay: TimeInterval
    private let resolve: (PanelLinkTarget) -> ExternalPanelLinkDestination?
    private let open: (PanelLinkTarget) -> Bool

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         armingDelay: TimeInterval = max(0.75, NSEvent.doubleClickInterval),
         resolve: @escaping (PanelLinkTarget) -> ExternalPanelLinkDestination?,
         open: @escaping (PanelLinkTarget) -> Bool) {
        self.now = now
        self.armingDelay = max(0.75, armingDelay)
        self.resolve = resolve
        self.open = open
    }

    @discardableResult
    func receive(_ href: String, expiresAt: TimeInterval? = nil) -> Prompt? {
        let receivedAt = now()
        guard pending == nil, receivedAt >= nextAdmission,
              expiresAt == nil || receivedAt < expiresAt! else { return nil }
        let destination: ExternalPanelLinkDestination?
        let notice: PanelLinkNotice?
        // Bound before trimming, URLComponents, display or logging. No rejected
        // payload is retained. In-app parsing and activation remain unchanged.
        if href.utf8.prefix(129).count <= 128, let target = PanelLinkTarget(href) {
            destination = resolve(target)
            notice = destination == nil ? .unavailable : nil
        } else {
            destination = nil
            notice = .invalid
        }
        let prompt = Prompt(destination: destination, notice: notice,
                            expiresAt: min(receivedAt + (destination == nil ? 5 : 60), expiresAt ?? .infinity),
                            armedAt: receivedAt + armingDelay)
        pending = prompt
        return prompt
    }

    func showNotice(_ notice: PanelLinkNotice) -> Prompt {
        let prompt = Prompt(destination: nil, notice: notice, expiresAt: now() + 5, armedAt: .infinity)
        pending = prompt
        return prompt
    }

    /// Consume once before resolving/opening, including on reentrant calls.
    /// A moved destination requires a new click; live title changes do not.
    @discardableResult
    func finish(id: UUID, confirm: Bool, isSocketCommand: Bool = false) -> String {
        guard let prompt = pending, prompt.id == id else { return "stale_confirmation" }
        if confirm, prompt.destination != nil, now() < prompt.armedAt { return "not_armed" }
        pending = nil
        nextAdmission = now() + 2
        guard confirm else { return "cancelled" }
        guard !isSocketCommand else { return "socket_command" }
        guard now() < prompt.expiresAt else { return "expired" }
        guard let destination = prompt.destination else { return "unavailable" }
        guard let live = resolve(destination.target) else { return "unavailable" }
        guard live.target == destination.target, live.workspaceID == destination.workspaceID else { return "destination_changed" }
        return open(destination.target) ? "opened" : "unavailable"
    }
}

/// Return, keypad Enter or Escape, or Command-W or Command-period, cancels on
/// the key-up of a press that began in the prompt. Acting on key-up keeps autorepeat of a held key from reaching
/// the window that regains focus; a repeat or key-up with no fresh key-down here
/// (a key already held when the prompt appeared) does nothing. No key confirms.
struct ExternalPanelLinkKeyGate {
    /// Return, keypad Enter, Escape.
    static let cancelKeyCodes: Set<UInt16> = [36, 76, 53]
    private var pressed: UInt16?

    /// Unmodified (Shift allowed) Return, keypad Enter or Escape; or Command
    /// with W or period by character, so any keyboard layout works.
    static func isCancelPress(keyCode: UInt16, characters: String?, flags: NSEvent.ModifierFlags) -> Bool {
        let modifiers = flags.intersection([.command, .control, .option])
        if modifiers.isEmpty { return cancelKeyCodes.contains(keyCode) }
        guard modifiers == .command else { return false }
        return ["w", "."].contains((characters ?? "").lowercased())
    }

    mutating func keyDown(keyCode: UInt16, isRepeat: Bool, cancels: Bool) {
        guard !isRepeat else { return }
        pressed = cancels ? keyCode : nil
    }

    /// True when this key-up ends a fresh cancel press.
    mutating func keyUp(keyCode: UInt16) -> Bool {
        guard let pressed, pressed == keyCode else { return false }
        self.pressed = nil
        return true
    }
}

/// A floating confirmation that never becomes main. Shown while another app is
/// active (a link clicked in Safari), it takes key focus without activating c11,
/// so Return and Escape reach it. Shown while c11 is active, it is click-only and
/// never key, so an agent's `open c11://` cannot take the operator's typing.
/// While key it owns every key event: cancel keys go through the key gate, every
/// other key (Space, Tab, other Command chords) is dropped, and nothing reaches
/// Confirm, the main menu or the window behind it.
final class ExternalPanelLinkWindow: NSPanel {
    var onCancelKey: (() -> Void)?
    /// Set at presentation from whether c11 was active; cleared when c11
    /// becomes active while the prompt is key.
    var takesKeyFocus = false
    private var keyGate = ExternalPanelLinkKeyGate()

    override var canBecomeKey: Bool { takesKeyFocus }
    override var canBecomeMain: Bool { false }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown:
            noteKeyDown(event)
        case .keyUp:
            noteKeyUp(event)
        default:
            super.sendEvent(event)
        }
    }

    /// AppKit does not dispatch a key-up to the window while Command is held,
    /// so the presenter's local monitor also forwards key-ups here. A second
    /// delivery of the same key-up is a no-op.
    func noteKeyUp(_ event: NSEvent) {
        if keyGate.keyUp(keyCode: event.keyCode) { onCancelKey?() }
    }

    /// Never super: Cancel's Return default-button match would fire on key-down
    /// and hand autorepeat to the window behind. Not key, it claims nothing.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isKeyWindow else { return false }
        if event.type == .keyDown { noteKeyDown(event) }
        return true
    }

    private func noteKeyDown(_ event: NSEvent) {
        keyGate.keyDown(keyCode: event.keyCode, isRepeat: event.isARepeat,
                        cancels: ExternalPanelLinkKeyGate.isCancelPress(
                            keyCode: event.keyCode, characters: event.charactersIgnoringModifiers,
                            flags: event.modifierFlags))
    }
}

/// A newly appeared control is not consent. Bind one fresh plain click to
/// this presentation, after a double-click interval and any required re-entry.
struct ExternalPanelLinkGesture {
    private let readyAt: TimeInterval
    private var mustReenter: Bool
    private var hasLeft: Bool
    private var downAt: TimeInterval?

    init(presentedAt: TimeInterval, doubleClickInterval: TimeInterval, pointerInside: Bool) {
        readyAt = presentedAt + max(0.75, doubleClickInterval)
        mustReenter = pointerInside
        hasLeft = !pointerInside
    }

    func isArmed(at now: TimeInterval) -> Bool { now >= readyAt && !mustReenter }

    mutating func pointer(inside: Bool) {
        if !inside { hasLeft = true; downAt = nil }
        else if hasLeft { mustReenter = false }
    }

    mutating func begin(at now: TimeInterval, plain: Bool, clickCount: Int, inside: Bool) -> Bool {
        downAt = nil
        guard isArmed(at: now), plain, clickCount == 1, inside else { return false }
        downAt = now
        return true
    }

    mutating func end(at now: TimeInterval, plain: Bool, clickCount: Int, inside: Bool) -> Bool {
        defer { downAt = nil }
        guard let downAt, now >= downAt, isArmed(at: now), plain, clickCount == 1, inside else { return false }
        return true
    }

    mutating func cancelPress() { downAt = nil }
}

final class ExternalPanelLinkButton: NSButton {
    let requestID: UUID
    private var gesture: ExternalPanelLinkGesture?
    private var confirmationTracking: NSTrackingArea?

    func armConfirmation() {
        guard let window else { return }
        let point = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        gesture = ExternalPanelLinkGesture(presentedAt: ProcessInfo.processInfo.systemUptime,
            doubleClickInterval: NSEvent.doubleClickInterval, pointerInside: bounds.contains(point))
        updateTrackingAreas()
        refreshArming()
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.75, NSEvent.doubleClickInterval)) { [weak self] in
            self?.refreshArming()
        }
    }

    private func refreshArming() {
        if let gesture { isEnabled = gesture.isArmed(at: ProcessInfo.processInfo.systemUptime) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let confirmationTracking { removeTrackingArea(confirmationTracking) }
        guard gesture != nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        confirmationTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        gesture?.pointer(inside: true)
        refreshArming()
    }

    override func mouseExited(with event: NSEvent) {
        gesture?.pointer(inside: false)
        refreshArming()
    }

    private func plain(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
    }

    private func inside(_ event: NSEvent) -> Bool {
        event.window === window && bounds.contains(convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        refreshArming()
        if gesture != nil {
            let visible = window?.isVisible == true
            let socket = SocketCommandContext.current != nil
            let armed = gesture?.isArmed(at: event.timestamp) == true
            let unmodified = plain(event)
            let inBounds = inside(event)
            let accepted = visible && !socket &&
                gesture?.begin(at: event.timestamp, plain: unmodified,
                               clickCount: event.clickCount, inside: inBounds) == true
            let result = accepted ? "accepted" : !visible ? "hidden" : socket ? "socket_command" :
                !armed ? "not_armed_at_event" : !unmodified ? "modified" :
                event.clickCount != 1 ? "multiple_click" : !inBounds ? "outside_window_or_bounds" : "refused"
            PanelLinkActivation.log(target: "", origin: "external", activation: "native_down", result: result)
            guard accepted else { return }
        }
        super.mouseDown(with: event)
        gesture?.cancelPress()
    }

    override func sendAction(_ action: Selector?, to target: Any?) -> Bool {
        if gesture != nil {
            let eventType = NSApp.currentEvent?.type.rawValue
            guard let event = NSApp.currentEvent, event.type == .leftMouseUp,
                  window?.isVisible == true, SocketCommandContext.current == nil,
                  gesture?.end(at: event.timestamp, plain: plain(event), clickCount: event.clickCount,
                               inside: inside(event)) == true else {
                let result = eventType == nil ? "missing_event" : eventType != NSEvent.EventType.leftMouseUp.rawValue ?
                    "unexpected_event_\(eventType!)" : "release_refused"
                PanelLinkActivation.log(target: "", origin: "external", activation: "native_action", result: result)
                gesture?.cancelPress()
                return false
            }
            PanelLinkActivation.log(target: "", origin: "external", activation: "native_action", result: "accepted")
        }
        return super.sendAction(action, to: target)
    }

    /// A click lands on the first press, as it did when the prompt could not
    /// become key; Confirm's gesture gate still decides whether it counts.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(title: String, requestID: UUID, target: AnyObject?, action: Selector) {
        self.requestID = requestID
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        self.bezelStyle = .rounded
        self.setButtonType(.momentaryPushIn)
        // No keyboard focus ring: Tab and Space never reach a button.
        self.refusesFirstResponder = true
    }

    required init?(coder: NSCoder) { return nil }
}

@MainActor
final class ExternalPanelLinkPresenter: NSObject, NSWindowDelegate {
    private let request: ExternalPanelLinkRequest
    private var panel: ExternalPanelLinkWindow?
    private var expiry: DispatchWorkItem?
    private var keyUpMonitor: Any?
    private var isReordering = false
    /// c11's main window when a from-another-app prompt took key. keyWindow is
    /// nil while c11 is inactive; mainWindow is not. Used only to hand key back
    /// when the operator switches to c11 while the prompt still holds it.
    private weak var mainWindowAtShow: NSWindow?

    var isPresenting: Bool { panel != nil }
    var presentedWindow: ExternalPanelLinkWindow? { panel }
    private var visibilityObservers: [(NotificationCenter, NSObjectProtocol)] = []

    init(resolve: @escaping (PanelLinkTarget) -> ExternalPanelLinkDestination?,
         open: @escaping (PanelLinkTarget) -> Bool) {
        request = ExternalPanelLinkRequest(resolve: resolve, open: open)
        super.init()
    }

    func receive(_ href: String, expiresAt: TimeInterval? = nil) {
        guard SocketCommandContext.current == nil,
              let prompt = request.receive(href, expiresAt: expiresAt) else { return }
        show(prompt)
        PanelLinkActivation.log(target: prompt.destination?.url ?? "", origin: "external",
                                activation: "request", result: prompt.destination == nil ? "notice" : "confirmation")
    }

    private func show(_ prompt: ExternalPanelLinkRequest.Prompt) {
        let window = ExternalPanelLinkWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 240),
            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        window.title = String(localized: "panelLink.external.title", defaultValue: "Outside c11 link")
        window.identifier = NSUserInterfaceItemIdentifier("c11.external-link.confirmation")
        window.setAccessibilityIdentifier("c11.external-link.confirmation")
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.becomesKeyOnlyIfNeeded = false
        window.level = .floating
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.delegate = self
        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 10
        func label(_ text: String, identifier: String, wraps: Bool = false) {
            let field = NSTextField(wrappingLabelWithString: text)
            field.font = .systemFont(ofSize: 13)
            // Trusted guidance must remain readable; destination titles are
            // untrusted display text and keep one bounded, truncated row.
            field.maximumNumberOfLines = wraps ? 0 : 1
            field.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
            field.preferredMaxLayoutWidth = 480
            field.setAccessibilityIdentifier(identifier)
            rows.addArrangedSubview(field)
            field.widthAnchor.constraint(equalToConstant: 480).isActive = true
        }
        if let destination = prompt.destination {
            label(String(localized: "panelLink.external.explanation", defaultValue: "An outside link wants to select this destination. Confirm only if you intended to open it."), identifier: "c11.external-link.explanation", wraps: true)
            if let title = destination.panelTitle {
                label(String(localized: "panelLink.preview.panel", defaultValue: "Panel: \(title)"), identifier: "c11.external-link.panel")
            }
            let title = destination.workspaceTitle
            label(String(localized: "panelLink.preview.workspace", defaultValue: "Workspace: \(title)"), identifier: "c11.external-link.workspace")
            label(destination.url, identifier: "c11.external-link.url")
        } else {
            label((prompt.notice ?? .unavailable).text, identifier: "c11.external-link.notice", wraps: true)
        }
        let row = Self.makeButtonRow(requestID: prompt.id, hasDestination: prompt.destination != nil, target: self)
        window.defaultButtonCell = row.cancel.cell as? NSButtonCell
        let confirmationButton = row.confirm
        rows.addArrangedSubview(row.stack)
        let content = NSView()
        content.addSubview(rows)
        rows.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            rows.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            rows.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            rows.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            rows.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20)
        ])
        window.contentView = content
        window.setContentSize(NSSize(width: 520, height: rows.fittingSize.height + 40))
        // The source app may be on a different display/Space from c11. The
        // pointer identifies the display for an outside click; no window rises.
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            // Place before assigning panel = window; otherwise windowDidMove cancels the prompt.
            window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2,
                                          y: frame.midY - window.frame.height / 2))
        }
        window.onCancelKey = { [weak self, id = prompt.id] in
            MainActor.assumeIsolated { self?.dismiss(id: id, confirm: false) }
        }
        // From another app the prompt takes key, never activation: the source
        // app stays active and no c11 window rises. With c11 active it stays
        // click-only and the operator's typing keeps its window.
        window.takesKeyFocus = !NSApp.isActive
        mainWindowAtShow = window.takesKeyFocus && !(NSApp.mainWindow is ExternalPanelLinkWindow) ? NSApp.mainWindow : nil
        panel = window
        if window.takesKeyFocus {
            window.makeKeyAndOrderFront(nil)
            keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak window] event in
                guard let window, event.window === window else { return event }
                window.noteKeyUp(event)
                return nil
            }
        } else {
            window.orderFrontRegardless()
        }
        content.layoutSubtreeIfNeeded()
        confirmationButton?.armConfirmation()
        let activation = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.becomeClickOnly() }
        }
        visibilityObservers.append((NotificationCenter.default, activation))
        for (center, name) in [
            (NotificationCenter.default, NSApplication.didHideNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.activeSpaceDidChangeNotification)
        ] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelPending() }
            }
            visibilityObservers.append((center, token))
        }
        let work = DispatchWorkItem { [weak self] in self?.dismiss(id: prompt.id, confirm: false) }
        expiry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, prompt.expiresAt - ProcessInfo.processInfo.systemUptime), execute: work)
    }

    /// Confirm, when there is a destination, then Cancel. Cancel is the
    /// rightmost button, where a habitual "proceed" click lands, and the only
    /// one marked for Return; Confirm starts disabled until its gesture arms.
    /// The window's key gate, not the buttons, handles Return and Escape.
    static func makeButtonRow(requestID: UUID, hasDestination: Bool, target: ExternalPanelLinkPresenter?)
        -> (stack: NSStackView, confirm: ExternalPanelLinkButton?, cancel: ExternalPanelLinkButton) {
        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 12
        var confirm: ExternalPanelLinkButton?
        if hasDestination {
            let button = ExternalPanelLinkButton(title: String(localized: "panelLink.external.confirm", defaultValue: "Confirm"),
                                   requestID: requestID, target: target, action: #selector(ExternalPanelLinkPresenter.confirmClicked(_:)))
            button.bezelStyle = .rounded
            button.keyEquivalent = ""
            button.isEnabled = false
            button.setAccessibilityIdentifier("c11.external-link.confirm")
            stack.addArrangedSubview(button)
            confirm = button
        }
        let cancel = ExternalPanelLinkButton(title: String(localized: "common.cancel", defaultValue: "Cancel"),
                              requestID: requestID, target: target, action: #selector(ExternalPanelLinkPresenter.cancelClicked(_:)))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\r"
        cancel.setAccessibilityIdentifier("c11.external-link.cancel")
        stack.addArrangedSubview(cancel)
        return (stack, confirm, cancel)
    }

    /// The operator switched to c11 (Command-Tab, Dock) while a prompt shown
    /// from another app was up: from now on it is click-only. If it still holds
    /// key, key goes to c11's main window from presentation; without one, the
    /// prompt reorders so AppKit picks a c11 window. The prompt stays up.
    func becomeClickOnly() {
        guard let panel, panel.takesKeyFocus else { return }
        panel.takesKeyFocus = false
        if let keyUpMonitor { NSEvent.removeMonitor(keyUpMonitor) }
        keyUpMonitor = nil
        defer { mainWindowAtShow = nil }
        guard panel.isKeyWindow else { return }
        if let main = mainWindowAtShow, main !== panel, main.isVisible, !main.isMiniaturized, main.canBecomeKey {
            main.makeKey()
        }
        if panel.isKeyWindow {
            isReordering = true
            panel.orderOut(nil)
            panel.orderFrontRegardless()
            isReordering = false
        }
    }

    @objc private func cancelClicked(_ sender: ExternalPanelLinkButton) {
        dismiss(id: sender.requestID, confirm: false)
    }

    @objc private func confirmClicked(_ sender: ExternalPanelLinkButton) {
        dismiss(id: sender.requestID, confirm: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === panel, let prompt = request.pending { dismiss(id: prompt.id, confirm: false) }
        return false
    }

    private func cancelPending() {
        if let prompt = request.pending { dismiss(id: prompt.id, confirm: false) }
    }

    func windowDidMove(_ notification: Notification) {
        guard let moved = notification.object as? NSWindow, moved === panel else { return }
        cancelPending()
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard !isReordering, let changed = notification.object as? NSWindow, changed === panel else { return }
        if !changed.isVisible { cancelPending() }
    }

    private func dismiss(id: UUID, confirm: Bool) {
        guard let prompt = request.pending, prompt.id == id else { return }
        if confirm, ProcessInfo.processInfo.systemUptime < prompt.armedAt { return }
        expiry?.cancel()
        expiry = nil
        for (center, token) in visibilityObservers { center.removeObserver(token) }
        visibilityObservers.removeAll()
        if let keyUpMonitor { NSEvent.removeMonitor(keyUpMonitor) }
        keyUpMonitor = nil
        mainWindowAtShow = nil
        panel?.delegate = nil
        panel?.onCancelKey = nil
        // Ordering out leaves key focus to AppKit: from another app it returns
        // to that app; c11 makes no window key.
        panel?.orderOut(nil)
        panel = nil
        let result = request.finish(id: id, confirm: confirm, isSocketCommand: SocketCommandContext.current != nil)
        PanelLinkActivation.log(target: prompt.destination?.url ?? "", origin: "external",
                                activation: confirm ? "confirm" : "cancel", result: result)
        if confirm && result != "opened" {
            // Keep the same admission occupied by a notice; never substitute a
            // different target or open another app after a stale confirmation.
            show(request.showNotice(result == "destination_changed" ? .destinationChanged : .unavailable))
        }
    }
}
