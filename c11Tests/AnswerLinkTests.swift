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

    func testReadsOnePanelOneLineAndTheQuestionItIsFor() throws {
        XCTAssertEqual(try AnswerLink.parse("c11://answer/\(id)?text=Yes%2C%20merge%20it").get(),
                       AnswerLink(panelID: id, text: "Yes, merge it", expectation: FeedAnswerExpectation()))
        XCTAssertEqual(try AnswerLink.parse("c11://answer/\(id)?ask=0123456789ABCDEF&text=ok&raised=5").get().expectation,
                       FeedAnswerExpectation(askID: "0123456789abcdef", raisedAtMs: 5))
        XCTAssertEqual(try AnswerLink.parse(" C11://Answer/\(id.uuidString.lowercased())?raised=1798779653123&text=1%2B1%20%26%20%C3%A9 ").get(),
                       AnswerLink(panelID: id, text: "1+1 & é", expectation: FeedAnswerExpectation(raisedAtMs: 1_798_779_653_123)))
    }

    func testRefusesEveryOtherSpelling() {
        for tail in ["", "?", "?text", "?raised=5", "?text=a&text=b", "?text=a&raised=1&raised=2", "?text=a&by=operator",
                     "?text=a&raised=", "?text=a&ask=", "?text=a&ask=0123", "?text=a&ask=0123456789abcdeg",
                     "?text=a&ask=0123456789abcdef&ask=0123456789abcdef", "?text=a&raised=-1", "?text=a&raised=1.5", "?text=a&raised=99999999999999999999",
                     "?text=a#x", "?text=a+b", "?text=a b", "?text=é", "?text=%FF", "/extra?text=a", "?text=a&"] {
            XCTAssertEqual(AnswerLink.parse("c11://answer/\(id)\(tail)"), .failure(.malformed), tail)
        }
        for href in ["c11://answer/panel:10?text=a", "c11://answer/?text=a", "c11://answer?text=a",
                     "c11://user@answer/\(id)?text=a", "c11://answer:80/\(id)?text=a", "c11h://answer/\(id)?text=a", // c11-2.0:keep (hidden alias)
                     "c11://panel/\(id)?text=a"] {
            XCTAssertEqual(AnswerLink.parse(href), .failure(.malformed), href)
        }
    }

    func testRefusesTextThatIsNotOneLineOfProse() {
        for text in ["", "%20", "a%0Ab", "a%0D", "a%0A", "a%E2%80%A8b", "a%C2%85b", "%1B%5B31m", "a%09b", "a%00", "a%C2%9Bb", "a%7F",
                     // Invisible or reordering: a tag letter, a right-to-left override, a zero-width space, a filler.
                     "Yes%F3%A0%81%A1", "a%E2%80%AEb", "a%E2%80%8Bb", "a%E3%85%A4b"] {
            XCTAssertEqual(AnswerLink.parse("c11://answer/\(id)?text=\(text)"), .failure(.text), text)
        }
        for count in [AnswerLink.maximumTextScalars + 1, AnswerLink.maximumHrefBytes] {
            let long = "c11://answer/\(id)?text=" + String(repeating: "x", count: count)
            XCTAssertEqual(AnswerLink.parse(long), .failure(.tooLong), "\(count)")
        }
        XCTAssertEqual(try? AnswerLink.parse("c11://answer/\(id)?text=%F0%9F%91%A9%E2%80%8D%F0%9F%9A%80%E2%9D%A4%EF%B8%8F").get().text, "👩‍🚀❤️")
        let longest = String(repeating: "x", count: AnswerLink.maximumTextScalars)
        XCTAssertEqual(try? AnswerLink.parse("c11://answer/\(id)?text=\(longest)").get().text, longest)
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
                            press: AnswerLinkPress(isKeydownOnLink: keydown ?? (click.kind == .keyboard), pageAgeMs: age),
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
        XCTAssertFalse(AnswerLinkPress([:]).isKeydownOnLink)
        XCTAssertNil(AnswerLinkPress([:]).pageAgeMs)
        let press = AnswerLinkPress(["keydownOnLink": true, "pageAge": 612.0])
        XCTAssertTrue(press.isKeydownOnLink)
        XCTAssertEqual(press.pageAgeMs, 612)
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
        PanelAttentionSnapshot(workspaceId: UUID(), surfaceId: id, flagReason: reason,
                               flagRaisedAt: reason == nil ? nil : Date(timeIntervalSince1970: seconds),
                               flagKind: kind, suppressed: false)
    }

    func testARaisedTimeMatchesOnlyItsOwnFlag() {
        func accepts(_ raised: Int64, _ attention: PanelAttentionSnapshot) -> Bool {
            FeedAnswerExpectation(raisedAtMs: raised).accepts(attention: attention, turnEndedAtMs: 7)
        }
        XCTAssertTrue(accepts(1_798_779_653_124, flag("Merge?")))
        XCTAssertTrue(accepts(1_798_779_653_123, flag("Merge?")), "a truncated time")
        XCTAssertFalse(accepts(1_798_779_653_126, flag("Merge?")))
        XCTAssertFalse(accepts(1_798_779_600_000, flag("Merge?")))
        XCTAssertFalse(accepts(1_798_779_653_124, flag(nil)), "the flag is down")
    }

    /// An edit to a flag's reason keeps its raise time, so the time alone
    /// would let yesterday's "Yes" answer today's question.
    func testAnAskIDNamesTheQuestionInItsOwnWords() throws {
        let asked = flag("Merge PR 12?")
        let row = FeedRow(workspaceID: UUID(), panelID: id, kind: nil, prompt: nil, options: nil, promptAvailable: false,
                          source: nil, sourceRank: nil, openedAtMs: nil, state: nil, requestID: nil, confirmation: nil,
                          blocking: nil, flag: FeedFlagFact(reason: "Merge PR 12?", raisedAtMs: 1_798_779_653_124, callerPanelID: nil))
        let askID = try XCTUnwrap(row.jsonObject()["ask_id"] as? String)
        XCTAssertEqual(askID.count, 16)
        let drawn = FeedAnswerExpectation(askID: askID, raisedAtMs: 1_798_779_653_124)
        XCTAssertTrue(drawn.accepts(attention: asked, turnEndedAtMs: nil))
        XCTAssertFalse(drawn.accepts(attention: flag("Delete the database?"), turnEndedAtMs: nil))
        XCTAssertFalse(drawn.accepts(attention: flag("Merge PR 12?", kind: PanelFlagKind(id: "merge-issue", name: "Merge Issue", color: .red, emoji: nil)),
                                     turnEndedAtMs: nil))
        XCTAssertFalse(drawn.accepts(attention: flag("Merge PR 12?", at: 1_798_779_700), turnEndedAtMs: nil))
        XCTAssertFalse(drawn.accepts(attention: flag(nil), turnEndedAtMs: 7))
    }

    func testAFinishedTurnsButtonAnswersThatTurnOnly() throws {
        let row = FeedRow(workspaceID: UUID(), panelID: id, kind: .turnEnd, prompt: nil, options: nil, promptAvailable: false,
                          source: nil, sourceRank: nil, openedAtMs: 7, state: nil, requestID: nil, confirmation: nil,
                          blocking: false, flag: nil)
        let drawn = FeedAnswerExpectation(askID: try XCTUnwrap(row.askID))
        XCTAssertTrue(drawn.accepts(attention: flag(nil), turnEndedAtMs: 7))
        XCTAssertFalse(drawn.accepts(attention: flag(nil), turnEndedAtMs: 8), "a later turn")
        XCTAssertFalse(drawn.accepts(attention: flag("Merge?"), turnEndedAtMs: 7), "a flag raised since")
        let unbound = FeedAnswerExpectation()
        XCTAssertTrue(unbound.accepts(attention: flag(nil), turnEndedAtMs: 8))
        XCTAssertFalse(unbound.accepts(attention: flag("Merge?"), turnEndedAtMs: 8), "an unbound link never answers a flag")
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
            let result = controller.answerFromLink(AnswerLink(panelID: id, text: text, expectation: FeedAnswerExpectation()), workspaceID: UUID())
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
