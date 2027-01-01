import Foundation

/// C11-798: `c11://answer/<panel-uuid>?text=<one percent-encoded line>` with an
/// optional `&raised=<raised_at_ms>`. One press on such a link, on a local page
/// in a browser panel, types the text into that panel through the same guarded
/// path as `c11 feed answer`. `PanelLinkTarget` refuses the spelling, so every
/// other route a c11 link can take (a terminal, markdown, mail, the address bar,
/// another app, the socket) still opens nothing and sends nothing.
struct AnswerLink: Equatable {
    enum Failure: Error, Equatable {
        case malformed
        /// Empty, more than one line, or holding a control character.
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
    let raisedAtMs: Int64?

    /// Whether `href` is meant as an answer link, well formed or not.
    static func claims(_ href: String) -> Bool {
        let head = href.drop(while: \.isWhitespace).prefix(prefix.count + 1).lowercased()
        guard head.hasPrefix(prefix) else { return false }
        return head.count == prefix.count || "/?#".contains(head.last!)
    }

    /// Reads the wire spelling, never a normalized URL: one UUID path, `text`
    /// once, `raised` at most once, nothing else. A raw `+` is refused, because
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
        var raisedAtMs: Int64?
        for pair in href[href.index(after: mark)...].split(separator: "&", omittingEmptySubsequences: false) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return .failure(.malformed) }
            switch parts[0] {
            case "text":
                guard text == nil, let decoded = String(parts[1]).removingPercentEncoding else {
                    return .failure(.malformed)
                }
                text = decoded
            case "raised":
                guard raisedAtMs == nil, parts[1].allSatisfy(\.isNumber),
                      let value = Int64(parts[1]), value > 0 else { return .failure(.malformed) }
                raisedAtMs = value
            default:
                return .failure(.malformed)
            }
        }
        guard let text else { return .failure(.malformed) }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              FeedAnswerTextPolicy.refusalCode(for: text) == nil else { return .failure(.text) }
        guard text.unicodeScalars.count <= maximumTextScalars else { return .failure(.tooLong) }
        return .success(AnswerLink(panelID: panelID, text: text, raisedAtMs: raisedAtMs))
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

extension PanelLinkWebClick {
    /// What a press on an answer link is judged on: the native input policy a
    /// panel link gets, then stricter rules, because this press types.
    /// - Return counts only as a keydown on the link itself. WebKit also reports
    ///   a click for a Return whose focus a page moved onto the link.
    /// - The page is a local file or a localhost page, and the web view shows
    ///   that same page. The operator's listed https origins, the markdown
    ///   renderer and a linked machine's viewer open panels but never answer.
    func answerVerdict(isMarkdownRenderer: Bool, refusesPanelLinks: Bool, isKeydown: Bool) -> Verdict {
        if let reason = policy.refusalReason(kind: kind, intent: intent, point: point, now: now) {
            return .refused(reason)
        }
        guard let kind else { return .refused("invalid_activation_kind") }
        guard (kind == .keyboard) == isKeydown else { return .refused("return_not_on_link") }
        guard !isMarkdownRenderer, !refusesPanelLinks,
              PanelLinkOriginPolicy.allows(scheme: originScheme, host: originHost, isMainFrame: policy.isMainFrame),
              showsItsOwnOrigin else { return .originRefused(kind) }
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
        case "flag_changed": self = .changed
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
    case malformed, text, tooLong, localOnly, downloaded, activation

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
        case .activation:
            return String(localized: "answerLink.notice.activation", defaultValue: "Not sent: press an answer link with a plain click, or with Return while it is focused.")
        }
    }
}

/// Sends an admitted press. Reached only from `PanelLinkActivation`'s handler,
/// after `answerVerdict` admitted the operator's own input; no socket method or
/// CLI verb leads here.
@MainActor
enum AnswerLinkDelivery {
    private static var repeats = AnswerLinkRepeatGuard()

    /// `notice` shows a line in the source panel (`true` keeps it until
    /// clicked); `log` records the result.
    static func press(_ link: AnswerLink, notice: @escaping @MainActor (String, Bool) -> Void,
                      log: @escaping @MainActor (String) -> Void) {
        guard repeats.begin(link.panelID, now: ProcessInfo.processInfo.systemUptime) else {
            log("repeat_ignored")
            return
        }
        let answer = PanelLinkFormat.sanitizedTitle(link.text)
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
