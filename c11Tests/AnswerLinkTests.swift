import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

/// C11-798: who may answer a seat from a page, and what one press does.
final class AnswerLinkTests: XCTestCase {
    private let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!

    // MARK: The link

    private let ask = "0123456789abcdef"

    func testReadsOnePanelOneLineAndTheQuestionItIsFor() throws {
        XCTAssertEqual(try AnswerLink.parse("c11://answer/\(id)?text=Yes%2C%20merge%20it&ask=\(ask)").get(),
                       AnswerLink(panelID: id, text: "Yes, merge it", askID: ask))
        XCTAssertEqual(try AnswerLink.parse(" C11://Answer/\(id.uuidString.lowercased())?ask=\(ask.uppercased())&text=1%2B1%20%26%20%C3%A9 ").get(),
                       AnswerLink(panelID: id, text: "1+1 & é", askID: ask))
    }

    func testRefusesEveryOtherSpelling() {
        let whole = "?text=a&ask=\(ask)"
        for tail in ["", "?", "?text=a", "?ask=\(ask)", "?text&ask=\(ask)", whole + "&text=b", whole + "&ask=\(ask)", whole + "&by=operator",
                     whole + "&raised=1798779653123", "?text=a&raised=1798779653123", "?text=a&ask=", "?text=a&ask=0123",
                     "?text=a&ask=0123456789abcdeg", whole + "#x", whole + "&", "?text=a+b&ask=\(ask)", "?text=a b&ask=\(ask)",
                     "?text=é&ask=\(ask)", "?text=%FF&ask=\(ask)", "/extra" + whole] {
            XCTAssertEqual(AnswerLink.parse("c11://answer/\(id)\(tail)"), .failure(.malformed), tail)
        }
        for href in ["c11://answer/panel:10", "c11://answer/", "c11://answer", "c11://user@answer/\(id)", "c11://answer:80/\(id)",
                     "c11h://answer/\(id)", "c11://panel/\(id)"] { // c11-2.0:keep (hidden alias)
            XCTAssertEqual(AnswerLink.parse(href + whole), .failure(.malformed), href)
        }
    }

    func testRefusesTextThatIsNotOneLineOfProse() {
        for text in ["", "%20", "a%0Ab", "a%0D", "a%0A", "a%E2%80%A8b", "a%C2%85b", "%1B%5B31m", "a%09b", "a%00", "a%C2%9Bb", "a%7F",
                     // Invisible or reordering: a tag letter, a right-to-left override, a zero-width space, a filler.
                     "Yes%F3%A0%81%A1", "a%E2%80%AEb", "a%E2%80%8Bb", "a%E3%85%A4b",
                     // Runs of joiners and emoji marks, which could carry hidden text.
                     "a%E2%80%8D%E2%80%8Db", "a%E2%80%8D", "%E2%80%8Da", "a%EF%B8%8F%EF%B8%8Eb", "a%E2%80%8D%EF%B8%8Fb"] {
            XCTAssertEqual(AnswerLink.parse("c11://answer/\(id)?ask=\(ask)&text=\(text)"), .failure(.text), text)
        }
        for count in [AnswerLink.maximumTextScalars + 1, AnswerLink.maximumHrefBytes] {
            let long = "c11://answer/\(id)?ask=\(ask)&text=" + String(repeating: "x", count: count)
            XCTAssertEqual(AnswerLink.parse(long), .failure(.tooLong), "\(count)")
        }
        XCTAssertEqual(try? AnswerLink.parse("c11://answer/\(id)?ask=\(ask)&text=%F0%9F%91%A9%E2%80%8D%F0%9F%9A%80%E2%9D%A4%EF%B8%8F%E2%80%8D%F0%9F%94%A5").get().text, "👩‍🚀❤️‍🔥")
        let longest = String(repeating: "x", count: AnswerLink.maximumTextScalars)
        XCTAssertEqual(try? AnswerLink.parse("c11://answer/\(id)?ask=\(ask)&text=\(longest)").get().text, longest)
    }

    /// The rule `c11 feed answer` and the link share.
    func testFeedAnswerTextRefusesEveryControlCharacter() {
        for value in Array(0x00...0x1F) + Array(0x7F...0x9F) {
            let text = "a\(Character(Unicode.Scalar(UInt32(value))!))b"
            XCTAssertNotNil(FeedAnswerTextPolicy.refusalCode(for: text), String(value, radix: 16))
        }
        XCTAssertNil(FeedAnswerTextPolicy.refusalCode(for: "Yes, é 👩‍🚀 – go"))
    }

    func testADownloadedFileIsNotTheOperatorsPage() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("answer-link-\(UUID()).html")
        try Data("<p>".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        removexattr(file.path, "com.apple.quarantine", 0)
        XCTAssertFalse(AnswerLink.isDownloadedFile(file))
        XCTAssertFalse(AnswerLink.isDownloadedFile(URL(string: file.absoluteString + "?a=1#b")))
        let mark = Array("0081;00000000;Safari;".utf8)
        XCTAssertEqual(setxattr(file.path, "com.apple.quarantine", mark, mark.count, 0, 0), 0)
        XCTAssertTrue(AnswerLink.isDownloadedFile(file))
        XCTAssertTrue(AnswerLink.isDownloadedFile(URL(fileURLWithPath: file.path + ".gone")), "an unreadable mark fails closed")
        XCTAssertFalse(AnswerLink.isDownloadedFile(URL(string: "http://localhost:3000/")))
    }

    /// Terminals, markdown, mail, the address bar, `open` and the socket all
    /// resolve a c11 link through `PanelLinkTarget`, so none of them answers.
    func testNoOtherRouteReadsAnAnswerLink() {
        let href = "c11://answer/\(id)?text=yes"
        XCTAssertNil(PanelLinkTarget(href))
        XCTAssertNil(PanelLinkTarget("c11://answer/\(id)"))
        XCTAssertTrue(browserCancelsPanelLinkNavigation(URL(string: href)))
        XCTAssertFalse(browserShouldOpenURLExternally(URL(string: href)!))
        XCTAssertTrue(AnswerLink.claims(href))
        XCTAssertTrue(AnswerLink.claims("\n C11://ANSWER"))
        XCTAssertFalse(AnswerLink.claims("c11://answers/\(id)"))
        XCTAssertFalse(AnswerLink.claims("c11://panel/\(id)"))
    }

    func testTheLogNamesThePanelAndNeverTheAnswer() {
        XCTAssertEqual(PanelLinkActivation.loggedTarget("c11://answer/\(id)?text=secret"), "c11://answer/\(id)")
        XCTAssertEqual(PanelLinkActivation.loggedTarget("c11://panel/\(id)?run=x"), "c11://panel/\(id)?run=x")
    }

    // MARK: The press

    private func click(_ scheme: String = "file", _ host: String = "", port: Int = 0, page: String? = "file:///tmp/page.html",
                       kind: PanelLinkNativeIntent.Kind = .pointer,
                       change: (inout PanelLinkWebClick) -> Void = { _ in }) -> PanelLinkWebClick {
        let point: CGPoint? = kind == .pointer ? CGPoint(x: 40, y: 12) : nil
        var click = PanelLinkWebClick(
            policy: PanelLinkActivationPolicy(trusted: true, supported: true, isMainFrame: true, isSocketCommand: false,
                                              isKeyWindow: true, isVisible: true, sameDocument: true),
            kind: kind, intent: PanelLinkNativeIntent(kind: kind, uptime: 10, point: point), point: point, now: 10.2,
            originScheme: scheme, originHost: host, originPort: port, pageURL: page.flatMap(URL.init(string:)))
        change(&click)
        return click
    }

    private func verdict(_ click: PanelLinkWebClick, markdown: Bool = false, remoteViewer: Bool = false,
                         keydown: Bool? = nil, age: Double? = 5_000) -> PanelLinkWebClick.Verdict {
        click.answerVerdict(isMarkdownRenderer: markdown, refusesPanelLinks: remoteViewer,
                            press: AnswerLinkPress(isKeydownOnLink: keydown ?? (click.kind == .keyboard), settledMs: age),
                            settleInterval: 0.5)
    }

    /// A website that asks for a double-click and swaps in a local page on the
    /// first click must not have the second one answer.
    func testOnlyASingleClickOnASettledPageAnswers() {
        XCTAssertEqual(verdict(click(), age: 499), .refused("page_just_appeared"))
        XCTAssertEqual(verdict(click(kind: .keyboard), age: 100), .refused("page_just_appeared"))
        XCTAssertEqual(verdict(click(), age: nil), .refused("page_just_appeared"))
        XCTAssertEqual(verdict(click(), age: 500), .admitted(.pointer))
        XCTAssertEqual(verdict(click { $0.intent?.clickCount = 2 }), .refused("multiple_click"))
    }

    func testTheListenersReportIsReadStrictly() {
        XCTAssertFalse(AnswerLinkPress([:], windowKeyFor: 9).isKeydownOnLink)
        XCTAssertNil(AnswerLinkPress([:], windowKeyFor: 9).settledMs)
        let body: [String: Any] = ["keydownOnLink": true, "pageAge": 612.0]
        XCTAssertTrue(AnswerLinkPress(body, windowKeyFor: nil).isKeydownOnLink)
        XCTAssertEqual(AnswerLinkPress(body, windowKeyFor: nil).settledMs, 612)
        XCTAssertEqual(AnswerLinkPress(body, windowKeyFor: 9).settledMs, 612)
        XCTAssertEqual(AnswerLinkPress(body, windowKeyFor: 0.2).settledMs, 200, "a popup over the page just closed")
    }

    func testAPlainClickOrReturnOnALocalPageIsAdmitted() {
        XCTAssertEqual(verdict(click()), .admitted(.pointer))
        XCTAssertEqual(verdict(click(kind: .keyboard)), .admitted(.keyboard))
        XCTAssertEqual(verdict(click("http", "localhost", port: 3000, page: "http://localhost:3000/a?b#c")), .admitted(.pointer))
        XCTAssertEqual(verdict(click("http", "127.0.0.1", page: "http://127.0.0.1/")), .admitted(.pointer))
        XCTAssertEqual(verdict(click("http", "::1", port: 8080, page: "http://[::1]:8080/")), .admitted(.pointer))
    }

    func testAnythingButTheOperatorsOwnInputIsRefused() {
        XCTAssertEqual(verdict(click { $0.policy.trusted = false }), .refused("untrusted_event"))
        XCTAssertEqual(verdict(click { $0.policy.isMainFrame = false }), .refused("subframe"))
        XCTAssertEqual(verdict(click { $0.policy.isSocketCommand = true }), .refused("socket_command"))
        XCTAssertEqual(verdict(click { $0.policy.isKeyWindow = false }), .refused("window_not_key"))
        XCTAssertEqual(verdict(click { $0.policy.isVisible = false }), .refused("view_hidden"))
        XCTAssertEqual(verdict(click { $0.policy.sameDocument = false }), .refused("document_changed"))
        XCTAssertEqual(verdict(click { $0.policy.supported = false }), .refused("unsupported_activation"))
        XCTAssertEqual(verdict(click { $0.intent = nil }), .refused("missing_native_input"))
        XCTAssertEqual(verdict(click { $0.now = 11.5 }), .refused("input_expired"))
        XCTAssertEqual(verdict(click { $0.point = CGPoint(x: 90, y: 12) }), .refused("input_point_mismatch"))
    }

    /// A Return pressed elsewhere whose focus a page moved onto the link
    /// reaches WebKit as a click, not as a keydown on the link.
    func testReturnCountsOnlyAsAKeydownOnTheLink() {
        XCTAssertEqual(verdict(click(kind: .keyboard), keydown: false), .refused("return_not_on_link"))
        XCTAssertEqual(verdict(click(), keydown: true), .refused("return_not_on_link"))
    }

    func testOnlyALocalPageShowingItselfMayAnswer() {
        // The operator's listed origins open panel links; they never answer.
        let listed = click("https", "mail.example.com", page: "https://mail.example.com/")
        XCTAssertEqual(listed.verdict(isMarkdownRenderer: false, refusesPanelLinks: false,
                                      listedOrigins: ["https://mail.example.com"]), .admitted(.pointer))
        XCTAssertEqual(verdict(listed), .originRefused(.pointer))
        XCTAssertEqual(verdict(click("http", "localhost.example.com", page: "http://localhost.example.com/")), .originRefused(.pointer))
        XCTAssertEqual(verdict(click("c11-show", "x", page: "c11-show://x/")), .originRefused(.pointer))
        // A local origin inherited by, or left over from, another page.
        for page in ["about:blank", "blob:http://localhost:3000/1", "http://localhost:4000/", "https://localhost:3000/",
                     "https://example.com/", "file:///tmp/a.html", nil] {
            XCTAssertEqual(verdict(click("http", "localhost", port: 3000, page: page)), .originRefused(.pointer), page ?? "nil")
        }
        XCTAssertEqual(verdict(click(page: "https://example.com/")), .originRefused(.pointer))
    }

    func testMarkdownAndALinkedMachinesViewerNeverAnswer() {
        XCTAssertEqual(verdict(click(), markdown: true), .originRefused(.pointer))
        XCTAssertEqual(verdict(click(), remoteViewer: true), .originRefused(.pointer))
    }

    // MARK: One press sends once

    func testASecondPressWaitsOutTheFirst() {
        var repeats = AnswerLinkRepeatGuard()
        let other = UUID()
        XCTAssertTrue(repeats.begin(id, now: 10))
        XCTAssertFalse(repeats.begin(id, now: 10.2), "a double-click's second click")
        XCTAssertTrue(repeats.begin(other, now: 10.2), "another seat is its own press")
        repeats.finish(id, typed: true, now: 11)
        XCTAssertTrue(repeats.isSettling(id, now: 13.9), "its receipt stays up")
        XCTAssertFalse(repeats.begin(id, now: 13.9))
        XCTAssertTrue(repeats.begin(id, now: 14.1))
        repeats.finish(id, typed: false, now: 14.2)
        XCTAssertFalse(repeats.isSettling(id, now: 14.3))
        XCTAssertTrue(repeats.begin(id, now: 14.3), "a press that typed nothing can be repeated at once")
    }

    // MARK: The ask he saw

    private func flag(_ reason: String?, at seconds: TimeInterval = 1_798_779_653.1236, kind: PanelFlagKind? = nil) -> PanelAttentionSnapshot {
        PanelAttentionSnapshot(workspaceId: UUID(), surfaceId: id, flagReason: reason, flagKind: kind,
                               flagRaisedAt: reason == nil ? nil : Date(timeIntervalSince1970: seconds), suppressed: false)
    }

    private func askID(_ flag: PanelAttentionSnapshot, turnEndedAtMs: Int64? = nil) -> String? {
        FeedAskID.current(attention: flag, turnEndedAtMs: turnEndedAtMs)
    }

    private func row(kind: FeedKind?, openedAtMs: Int64? = nil, flag: FeedFlagFact? = nil) -> FeedRow {
        FeedRow(workspaceID: UUID(), panelID: id, kind: kind, prompt: nil, options: nil, promptAvailable: false, source: nil,
                sourceRank: nil, openedAtMs: openedAtMs, state: nil, requestID: nil, confirmation: nil, blocking: nil, flag: flag)
    }

    /// An edit to a flag's reason keeps its raise time, so the time alone
    /// would let an old "Yes" answer a new question.
    func testAnAskIDNamesTheQuestionInItsOwnWords() throws {
        let fact = FeedFlagFact(reason: "Merge PR 12?", raisedAtMs: 1_798_779_653_124, callerPanelID: nil)
        let drawn = try XCTUnwrap(row(kind: nil, flag: fact).jsonObject()["ask_id"] as? String)
        XCTAssertEqual(drawn.count, 16)
        XCTAssertEqual(askID(flag("Merge PR 12?")), drawn)
        XCTAssertEqual(askID(flag("Merge PR 12?"), turnEndedAtMs: 7), drawn, "a flag speaks for its panel")
        XCTAssertNotEqual(askID(flag("Merge PR 13?")), drawn)
        XCTAssertNotEqual(askID(flag("Merge PR 12?", at: 1_798_779_700)), drawn)
        let kind = PanelFlagKind(id: "merge-issue", name: "Merge Issue", color: .red, emoji: nil)
        XCTAssertNotEqual(askID(flag("Merge PR 12?", kind: kind)), drawn)
        let renamed = PanelFlagKind(id: "merge-issue", name: "Production Issue", color: .red, emoji: nil)
        XCTAssertNotEqual(askID(flag("Merge PR 12?", kind: renamed)), askID(flag("Merge PR 12?", kind: kind)))
        XCTAssertNil(askID(flag(nil)), "the flag is down")
    }

    func testAFinishedTurnsAskIDNamesThatTurn() throws {
        let drawn = try XCTUnwrap(row(kind: .turnEnd, openedAtMs: 7).askID)
        XCTAssertEqual(askID(flag(nil), turnEndedAtMs: 7), drawn)
        XCTAssertNotEqual(askID(flag(nil), turnEndedAtMs: 8), drawn, "a later turn")
        XCTAssertNotEqual(askID(flag("Merge?"), turnEndedAtMs: 7), drawn, "a flag raised since")
        XCTAssertNil(row(kind: .question, openedAtMs: 7).askID, "a blocking question is not answered this way")
    }

    // MARK: The receipt

    func testTheReceiptSaysWhetherAnythingWasTyped() {
        func receipt(_ code: String, _ data: [String: Any] = ["retry": "safe"]) -> AnswerLinkReceipt {
            AnswerLinkReceipt(.err(code: code, message: code, data: data))
        }
        XCTAssertEqual(AnswerLinkReceipt(.ok(["submitted": true])), .sent)
        XCTAssertEqual(receipt("unavailable"), .closed)
        XCTAssertEqual(receipt("not_ready", [:]), .notReady)
        XCTAssertEqual(receipt("ineligible"), .notWaiting)
        XCTAssertEqual(receipt("ask_changed"), .changed)
        XCTAssertEqual(receipt("submit_pending"), .busy)
        XCTAssertEqual(receipt("input_guard_refused", ["reason": "draft"]), .draft)
        XCTAssertEqual(receipt("input_guard_refused", ["reason": "dialog"]), .dialog)
        XCTAssertEqual(receipt("input_guard_refused", ["reason": "unavailable"]), .promptUnreadable)
        XCTAssertEqual(receipt("hc_input_disconnected"), .failed)
        for code in ["pasted_not_submitted", "submit_unconfirmed", "target_lost"] {
            XCTAssertEqual(receipt(code, ["retry": "unsafe"]), .uncertain, code)
        }
        XCTAssertEqual(receipt("internal_error", [:]), .uncertain, "an unknown end is never called safe")
        XCTAssertTrue(AnswerLinkReceipt.uncertain.typed)
        XCTAssertFalse(AnswerLinkReceipt.draft.typed)
    }

    /// `feed.answer` reads empty text as "open the panel"; a press never does.
    @MainActor
    func testAnEmptyOrMultilineAnswerNeverReachesThePanel() {
        let controller = TerminalController.makeForTesting()
        for (text, expected) in [("", "empty_answer"), ("  ", "empty_answer"), ("a\nb", "multiline_unsupported"), ("\u{1B}x", "not_prose")] {
            let result = controller.answerFromLink(AnswerLink(panelID: id, text: text, askID: ask), workspaceID: UUID())
            guard case .err(let code, _, _) = result else { return XCTFail(text) }
            XCTAssertEqual(code, expected)
        }
    }

    func testTheCapabilityIsAdvertised() {
        let entry = CapabilityFeatures.current.payload.first { $0["id"] as? String == "links.answer" }
        XCTAssertEqual(entry?["version"] as? Int, 1)
    }
}

/// C11-799: a space around a flag's reason is trimmed, not refused.
final class FlagReasonTrimTests: XCTestCase {
    private func reason(_ raw: Any?) -> String? { try? PanelAttentionReason.validate(raw).get() }

    func testASurroundingSpaceNoLongerCostsTheFlag() {
        XCTAssertEqual(reason("Need a call "), "Need a call")
        XCTAssertEqual(reason("\n Need a call\t\n"), "Need a call")
        let longest = String(repeating: "x", count: PanelAttentionReason.maxLength)
        XCTAssertEqual(reason(longest + "  "), longest)
    }

    func testAnEmptyOrMultilineReasonIsStillRefused() {
        for raw: Any? in ["", " ", " \n\t ", "two\nlines", String(repeating: "x", count: PanelAttentionReason.maxLength + 1), 5, nil] {
            XCTAssertNil(reason(raw), "\(String(describing: raw))")
        }
    }
}
