import AppKit

/// C11-798: `c11://answer/<panel-uuid>?text=<one percent-encoded line>&ask=<ask_id>`,
/// where `ask` is the feed row's `ask_id`. One press on such a link, on a local page
/// in a browser panel, types the text into that panel through the same guarded
/// path as `c11 feed answer`. `PanelLinkTarget` refuses the spelling, so every
/// other route a c11 link can take (a terminal, markdown, mail, the address bar,
/// another app, the socket) still opens nothing and sends nothing.
struct AnswerLink: Equatable {
    enum Failure: Error, Equatable {
        case malformed
        /// Empty, more than one line, or holding a control or invisible character.
        case text
        case tooLong
    }

    /// The listener's own bound on an `href`.
    static let maximumHrefBytes = 16 * 1024
    /// An answer a button gives is a line, not a document.
    static let maximumTextScalars = 500
    private static let prefix = "\(PanelLinkFormat.scheme)://answer"

    let panelID: UUID
    let text: String
    /// The question the button was drawn for (`FeedAskID`).
    let askID: String

    /// Whether `href` is meant as an answer link, well formed or not.
    static func claims(_ href: String) -> Bool {
        let head = href.drop(while: \.isWhitespace).prefix(prefix.count + 1).lowercased()
        guard head.hasPrefix(prefix) else { return false }
        return head.count == prefix.count || "/?#".contains(head.last!)
    }

    /// Reads the wire spelling, never a normalized URL: one UUID path, `text`
    /// once, `ask` once, nothing else. A raw `+` is refused, because
    /// form encoding means a space by it and percent encoding a plus.
    static func parse(_ href: String) -> Result<AnswerLink, Failure> {
        guard href.utf8.count <= maximumHrefBytes else { return .failure(.tooLong) }
        let href = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard href.utf8.allSatisfy({ (0x21...0x7E).contains($0) }),
              !href.contains("#"), !href.contains("+"),
              let mark = href.firstIndex(of: "?") else { return .failure(.malformed) }
        let head = href[..<mark].lowercased()
        guard head.hasPrefix(prefix + "/"),
              let panelID = UUID(uuidString: String(head.dropFirst(prefix.count + 1))) else {
            return .failure(.malformed)
        }
        var text: String?
        var askID: String?
        for pair in href[href.index(after: mark)...].split(separator: "&", omittingEmptySubsequences: false) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return .failure(.malformed) }
            switch parts[0] {
            case "text":
                guard text == nil, let decoded = String(parts[1]).removingPercentEncoding else {
                    return .failure(.malformed)
                }
                text = decoded
            case "ask":
                guard askID == nil, parts[1].count == 16, parts[1].allSatisfy(\.isHexDigit) else {
                    return .failure(.malformed)
                }
                askID = parts[1].lowercased()
            default:
                return .failure(.malformed)
            }
        }
        guard let text, let askID else { return .failure(.malformed) }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              FeedAnswerTextPolicy.refusalCode(for: text) == nil,
              !holdsInvisibleText(text) else { return .failure(.text) }
        guard text.unicodeScalars.count <= maximumTextScalars else { return .failure(.tooLong) }
        return .success(AnswerLink(panelID: panelID, text: text, askID: askID))
    }

    /// Whether the receipt would hide or reorder part of `text`. A joiner or an
    /// emoji presentation mark is ordinary language after a visible character,
    /// once (or a mark, then a joiner, as in some emoji); a run of them is not.
    private static func holdsInvisibleText(_ text: String) -> Bool {
        let joiners: Set<UInt32> = [0x200C, 0x200D], marks: Set<UInt32> = [0xFE0E, 0xFE0F]
        var previous: UInt32?
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if marks.contains(value) {
                guard let previous, !marks.contains(previous), !joiners.contains(previous) else { return true }
            } else if joiners.contains(value) {
                guard let previous, !joiners.contains(previous) else { return true }
            } else if scalar.properties.generalCategory == .format || scalar.properties.isDefaultIgnorableCodePoint {
                return true
            }
            previous = value
        }
        return previous.map(joiners.contains) ?? false
    }

    /// Whether macOS marked this page's file as downloaded from elsewhere
    /// (`com.apple.quarantine`): such a file is on this Mac but is not the
    /// operator's page. A file whose mark cannot be read counts as downloaded.
    static func isDownloadedFile(_ pageURL: URL?) -> Bool {
        guard let pageURL, pageURL.isFileURL else { return false }
        if getxattr(pageURL.path, "com.apple.quarantine", nil, 0, 0, 0) >= 0 { return true }
        return errno != ENOATTR
    }
}

/// What the listener adds for an answer link, from its own content world.
struct AnswerLinkPress {
    /// A keydown whose focus was the link itself, not something inside it.
    var isKeydownOnLink: Bool
    /// How long this page has been in front of the operator: since its document
    /// appeared (or came back from history) and since its window became key,
    /// whichever is later.
    var settledMs: Double?

    init(isKeydownOnLink: Bool, settledMs: Double?) {
        self.isKeydownOnLink = isKeydownOnLink
        self.settledMs = settledMs
    }

    init(_ body: [String: Any], windowKeyFor: TimeInterval?) {
        self.init(isKeydownOnLink: body["keydownOnLink"] as? Bool == true, settledMs: (body["pageAge"] as? Double).map {
            min($0, windowKeyFor.map { $0 * 1000 } ?? .infinity)
        })
    }
}

extension PanelLinkWebClick {
    /// What a press on an answer link is judged on: the native input policy a
    /// panel link gets, then stricter rules, because this press types.
    /// - Return counts only as a keydown on the link itself. WebKit also reports
    ///   a click for a Return whose focus a page moved onto the link.
    /// - The page is a local file or a localhost page, and the web view shows
    ///   that same page. The operator's listed https origins, the markdown
    ///   renderer and a linked machine's viewer open panels but never answer.
    /// - One single click, on a page that has been up, in a window that has been
    ///   key, for a double-click's length. Otherwise a website could ask for a
    ///   double-click, then swap in a local page or close the popup that covers
    ///   one on the first click, and have the second land on its button.
    func answerVerdict(isMarkdownRenderer: Bool, refusesPanelLinks: Bool, press: AnswerLinkPress,
                       settleInterval: TimeInterval) -> Verdict {
        if let reason = policy.refusalReason(kind: kind, intent: intent, point: point, now: now) {
            return .refused(reason)
        }
        guard let kind else { return .refused("invalid_activation_kind") }
        guard (kind == .keyboard) == press.isKeydownOnLink else { return .refused("return_not_on_link") }
        guard !isMarkdownRenderer, !refusesPanelLinks,
              PanelLinkOriginPolicy.allows(scheme: originScheme, host: originHost, isMainFrame: policy.isMainFrame),
              showsItsOwnOrigin else { return .originRefused(kind) }
        guard let settled = press.settledMs, settled >= settleInterval * 1000 else { return .refused("page_just_appeared") }
        guard kind == .keyboard || intent?.clickCount == 1 else { return .refused("multiple_click") }
        return .admitted(kind)
    }

    private var showsItsOwnOrigin: Bool {
        guard let pageURL, let scheme = pageURL.scheme?.lowercased(), scheme == originScheme.lowercased() else {
            return false
        }
        if scheme == "file" { return true }
        let standardPort = scheme == "https" ? 443 : 80
        func bare(_ host: String) -> String { host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]")) }
        return bare(pageURL.host ?? "") == bare(originHost)
            && (pageURL.port ?? standardPort) == (originPort == 0 ? standardPort : originPort)
    }
}

/// When c11's key window last changed, for `AnswerLinkPress.settledMs`.
@MainActor
enum AnswerLinkKeyWindow {
    private static weak var window: NSWindow?
    private static var since: TimeInterval = 0
    private static var observer: NSObjectProtocol?

    static func startWatching() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: nil) { note in
            let keyed = note.object as? NSWindow
            MainActor.assumeIsolated {
                window = keyed
                since = ProcessInfo.processInfo.systemUptime
            }
        }
    }

    /// Nil when `candidate` was key before the watch began.
    static func keyFor(_ candidate: NSWindow?) -> TimeInterval? {
        guard let candidate, candidate === window else { return nil }
        return ProcessInfo.processInfo.systemUptime - since
    }
}

/// One press sends once: the second click of a double-click, or a press again
/// while an answer is going out or just went, does nothing and leaves the
/// receipt in place.
struct AnswerLinkRepeatGuard {
    static let cooldown: TimeInterval = 3
    private var sending: Set<UUID> = []
    private var typedAt: [UUID: TimeInterval] = [:]

    mutating func begin(_ panelID: UUID, now: TimeInterval) -> Bool {
        typedAt = typedAt.filter { now - $0.value < Self.cooldown }
        guard typedAt[panelID] == nil else { return false }
        return sending.insert(panelID).inserted
    }

    /// Whether the last press for this panel still has its receipt to show.
    func isSettling(_ panelID: UUID, now: TimeInterval) -> Bool {
        sending.contains(panelID) || typedAt[panelID].map { now - $0 < Self.cooldown } == true
    }

    mutating func finish(_ panelID: UUID, typed: Bool, now: TimeInterval) {
        sending.remove(panelID)
        if typed { typedAt[panelID] = now }
    }
}

/// What the operator is told after a press, read from the guarded path's reply.
enum AnswerLinkReceipt: Equatable {
    case sent
    /// Nothing was typed.
    case closed, notReady, draft, dialog, promptUnreadable, notWaiting, changed, busy, failed
    /// Something was typed and not confirmed as sent.
    case uncertain

    init(_ result: TerminalController.V2CallResult) {
        guard case .err(let code, _, let data) = result else { self = .sent; return }
        let fields = data as? [String: Any] ?? [:]
        switch code {
        case "unavailable": self = .closed
        case "not_ready": self = .notReady
        case "ineligible": self = .notWaiting
        case "ask_changed": self = .changed
        case "submit_pending": self = .busy
        case "input_guard_refused":
            switch fields["reason"] as? String {
            case PromptInputState.draft.rawValue: self = .draft
            case PromptInputState.dialog.rawValue: self = .dialog
            default: self = .promptUnreadable
            }
        default: self = fields["retry"] as? String == "safe" ? .failed : .uncertain
        }
    }

    var typed: Bool { self == .sent || self == .uncertain }

    func text(seat: String, answer: String) -> String {
        switch self {
        case .sent:
            return String(localized: "answerLink.receipt.sent", defaultValue: "Sent to \(seat): “\(answer)”")
        case .closed:
            return String(localized: "answerLink.receipt.closed", defaultValue: "Not sent: that panel is closed. Nothing was typed.")
        case .notReady:
            return String(localized: "answerLink.receipt.notReady", defaultValue: "Not sent to \(seat): its terminal is not ready. Nothing was typed, so pressing again is safe.")
        case .draft:
            return String(localized: "answerLink.receipt.draft", defaultValue: "Not sent to \(seat): its prompt holds unsent text. Nothing was typed; pressing again is safe once the prompt is clear.")
        case .dialog:
            return String(localized: "answerLink.receipt.dialog", defaultValue: "Not sent to \(seat): a dialog is open there. Nothing was typed; pressing again is safe once it is closed.")
        case .promptUnreadable:
            return String(localized: "answerLink.receipt.promptUnreadable", defaultValue: "Not sent to \(seat): c11 could not see an empty prompt there. Nothing was typed, so pressing again is safe.")
        case .notWaiting:
            return String(localized: "answerLink.receipt.notWaiting", defaultValue: "Not sent to \(seat): it is not waiting for this answer. Nothing was typed.")
        case .changed:
            return String(localized: "answerLink.receipt.changed", defaultValue: "Not sent to \(seat): this button is for an earlier question. Nothing was typed; reload the page to see the current one.")
        case .busy:
            return String(localized: "answerLink.receipt.busy", defaultValue: "Not sent to \(seat): other input is going in there. Nothing was typed, so pressing again is safe.")
        case .failed:
            return String(localized: "answerLink.receipt.failed", defaultValue: "Not sent to \(seat): c11 could not type there. Nothing was typed, so pressing again is safe.")
        case .uncertain:
            return String(localized: "answerLink.receipt.uncertain", defaultValue: "Check \(seat) before pressing again: the answer may be in its prompt, but c11 could not confirm it was sent. Click this notice to close it.")
        }
    }
}

enum AnswerLinkNotice {
    case malformed, text, tooLong, localOnly, downloaded, pageJustAppeared, activation

    init(_ failure: AnswerLink.Failure) {
        switch failure {
        case .malformed: self = .malformed
        case .text: self = .text
        case .tooLong: self = .tooLong
        }
    }

    var message: String {
        switch self {
        case .malformed:
            return String(localized: "answerLink.notice.malformed", defaultValue: "Not sent: this answer link is not valid. Nothing was typed.")
        case .text:
            return String(localized: "answerLink.notice.text", defaultValue: "Not sent: an answer must be one line of plain text. Nothing was typed.")
        case .tooLong:
            return String(localized: "answerLink.notice.tooLong", defaultValue: "Not sent: this answer is too long for a link. Nothing was typed.")
        case .localOnly:
            return String(localized: "answerLink.notice.localOnly", defaultValue: "Not sent: answer links work only on local files and localhost pages.")
        case .downloaded:
            return String(localized: "answerLink.notice.downloaded", defaultValue: "Not sent: this page is a downloaded file, and answer links do not work on those. Nothing was typed.")
        case .pageJustAppeared:
            return String(localized: "answerLink.notice.pageJustAppeared", defaultValue: "Not sent: this page had only just appeared. Nothing was typed, so pressing again is safe.")
        case .activation:
            return String(localized: "answerLink.notice.activation", defaultValue: "Not sent: press an answer link with one plain click, or with Return while it is focused.")
        }
    }
}

/// Sends an admitted press. Reached only from `PanelLinkActivation`'s handler,
/// after `answerVerdict` admitted the operator's own input; no socket method or
/// CLI verb leads here.
@MainActor
enum AnswerLinkDelivery {
    private static var repeats = AnswerLinkRepeatGuard()

    static func isSettling(_ panelID: UUID) -> Bool {
        repeats.isSettling(panelID, now: ProcessInfo.processInfo.systemUptime)
    }

    /// `notice` shows a line in the source panel (`true` keeps it until
    /// clicked); `log` records the result.
    static func press(_ link: AnswerLink, notice: @escaping @MainActor (String, Bool) -> Void,
                      log: @escaping @MainActor (String) -> Void) {
        guard repeats.begin(link.panelID, now: ProcessInfo.processInfo.systemUptime) else {
            log("repeat_ignored")
            return
        }
        // The whole text: the parser admits nothing a receipt could not show.
        let answer = link.text
        guard let workspace = AppDelegate.shared?.workspaceContainingPanel(panelId: link.panelID)?.workspace else {
            repeats.finish(link.panelID, typed: false, now: ProcessInfo.processInfo.systemUptime)
            notice(AnswerLinkReceipt.closed.text(seat: "", answer: answer), false)
            log("\(AnswerLinkReceipt.closed)")
            return
        }
        let seat = PanelLinkFormat(kind: .panel, id: link.panelID,
                                   title: workspace.panelTitle(panelId: link.panelID) ?? "").title
        let workspaceID = workspace.id
        let controller = TerminalController.shared
        notice(String(localized: "answerLink.receipt.sending", defaultValue: "Sending the answer to \(seat)…"), false)
        // The guarded path waits on main for each step, so it runs off main.
        DispatchQueue.global(qos: .userInitiated).async {
            let receipt = AnswerLinkReceipt(controller.answerFromLink(link, workspaceID: workspaceID))
            DispatchQueue.main.async {
                repeats.finish(link.panelID, typed: receipt.typed, now: ProcessInfo.processInfo.systemUptime)
                notice(receipt.text(seat: seat, answer: answer), receipt == .uncertain)
                log("\(receipt)")
            }
        }
    }
}
