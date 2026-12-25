import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

final class MailboxDispatchLogTests: XCTestCase {

    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("c11-mailbox-log-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempRoot,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        if let tempRoot, FileManager.default.fileExists(atPath: tempRoot.path) {
            try FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        try super.tearDownWithError()
    }

    private func makeLog() -> (MailboxDispatchLog, URL) {
        let url = tempRoot.appendingPathComponent("_dispatch.log")
        return (
            MailboxDispatchLog(
                url: url,
                label: "com.stage11.c11.mailbox.log.test-\(UUID().uuidString)"
            ),
            url
        )
    }

    private func readLines(_ url: URL) throws -> [String] {
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }

    // MARK: - One line per event

    func testAppendWritesOneNDJSONLine() throws {
        let (log, url) = makeLog()
        log.append(
            .received(id: "01K3A2B7X8PQRTVWYZ0123456J", from: "builder", to: "watcher", topic: nil)
        )
        log.flush()

        let lines = try readLines(url)
        XCTAssertEqual(lines.count, 1)
        let obj = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        XCTAssertEqual(obj?["event"] as? String, "received")
        XCTAssertEqual(obj?["id"] as? String, "01K3A2B7X8PQRTVWYZ0123456J")
        XCTAssertEqual(obj?["from"] as? String, "builder")
        XCTAssertEqual(obj?["to"] as? String, "watcher")
        XCTAssertNil(obj?["topic"])
    }

    // MARK: - Every event variant encodes

    func testEveryEventVariantSerializes() throws {
        let (log, url) = makeLog()
        log.append(.received(id: "A", from: "builder", to: nil, topic: "ci.status"))
        log.append(.resolved(id: "A", recipients: ["watcher", "tester"]))
        log.append(.copied(id: "A", recipient: "watcher"))
        log.append(.handler(
            id: "A",
            recipient: "watcher",
            handler: "stdin",
            outcome: .ok,
            bytes: 67,
            elapsedMs: 12,
            reason: nil
        ))
        log.append(.rejected(id: "B", reason: "invalid ULID"))
        log.append(.cleaned(id: "A"))
        log.append(.replayed(id: "C"))
        log.append(.gc(tempFilesRemoved: 3))
        log.flush()

        let lines = try readLines(url)
        XCTAssertEqual(lines.count, 8)
        for line in lines {
            let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            XCTAssertNotNil(obj?["ts"])
            XCTAssertNotNil(obj?["event"])
        }
    }

    // MARK: - Prior content is preserved on second open

    func testAppendPreservesPriorContent() throws {
        let (log1, url) = makeLog()
        log1.append(.cleaned(id: "A"))
        log1.flush()

        // A second log handle (e.g., a dispatcher restart) should NOT truncate.
        let log2 = MailboxDispatchLog(
            url: url,
            label: "com.stage11.c11.mailbox.log.second-\(UUID().uuidString)"
        )
        log2.append(.cleaned(id: "B"))
        log2.flush()

        let lines = try readLines(url)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("\"A\""))
        XCTAssertTrue(lines[1].contains("\"B\""))
    }

    // MARK: - Concurrent appends

    /// The off-main utility queue serializes writes; 16 concurrent producers
    /// must not interleave partial NDJSON lines.
    func testSixteenConcurrentAppendsProduceSixteenValidLines() throws {
        let (log, url) = makeLog()
        let count = 16

        DispatchQueue.concurrentPerform(iterations: count) { index in
            log.append(.cleaned(id: "id-\(index)"))
        }
        log.flush()

        let lines = try readLines(url)
        XCTAssertEqual(lines.count, count, "one NDJSON line per append")

        var seenIds = Set<String>()
        for line in lines {
            let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            XCTAssertNotNil(obj)
            XCTAssertEqual(obj?["event"] as? String, "cleaned")
            if let id = obj?["id"] as? String {
                seenIds.insert(id)
            }
        }
        XCTAssertEqual(seenIds.count, count, "every thread's id is present exactly once")
    }

    // MARK: - Schema fidelity

    func testReceivedOmitsNilToAndTopic() throws {
        let str = MailboxDispatchLog.serialize(
            event: .received(id: "A", from: "builder", to: nil, topic: nil),
            at: Date(timeIntervalSince1970: 0)
        )
        XCTAssertTrue(str.hasSuffix("\n"))
        let data = Data(str.dropLast().utf8)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(obj?["event"] as? String, "received")
        XCTAssertNil(obj?["to"])
        XCTAssertNil(obj?["topic"])
    }

    func testHandlerOmitsNilBytesAndElapsed() throws {
        let str = MailboxDispatchLog.serialize(
            event: .handler(id: "A", recipient: "w", handler: "silent", outcome: .ok, bytes: nil, elapsedMs: nil, reason: nil),
            at: Date(timeIntervalSince1970: 0)
        )
        let data = Data(str.dropLast().utf8)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertNil(obj?["bytes"])
        XCTAssertNil(obj?["elapsed_ms"])
        XCTAssertEqual(obj?["outcome"] as? String, "ok")
    }

    /// `claim_failed` is a stdin handler line carrying the errno, so `trace`
    /// shows why a push typed nothing.
    func testClaimFailedSerializesAsStdinHandlerWithErrno() throws {
        let str = MailboxDispatchLog.serialize(
            event: .claimFailed(id: "A", recipient: "w", errno: EACCES),
            at: Date(timeIntervalSince1970: 0)
        )
        let obj = try JSONSerialization.jsonObject(with: Data(str.dropLast().utf8)) as? [String: Any]
        XCTAssertEqual(obj?["event"] as? String, "handler")
        XCTAssertEqual(obj?["handler"] as? String, "stdin")
        XCTAssertEqual(obj?["outcome"] as? String, "claim_failed")
        XCTAssertEqual(obj?["errno"] as? Int, Int(EACCES))
    }
}

/// C11-517: a draft hold is named in plain words. Naming it does not type,
/// submit, or clear the composer. `MailboxDoorbell.decide` still skips a draft.
final class MailboxHoldNoticeTests: XCTestCase {

    private func recheck(_ reason: String) -> String {
        MailboxDispatchLog.serialize(
            event: .doorbellRecheck(id: "A", recipient: "watcher", reason: reason, nextMs: 5_000),
            at: Date(timeIntervalSince1970: 0)
        )
    }

    func testDraftRecheckNamesTheHold() {
        let shown = MailboxHoldNotice.annotated(recheck("draft"))
        XCTAssertTrue(shown.contains("\"reason\":\"draft\""))
        XCTAssertTrue(shown.contains("held: recipient has a draft"))
        XCTAssertFalse(shown.contains("answering a question"))
        XCTAssertFalse(shown.contains("unreadable"))
    }

    func testDialogAndUnreadablePromptAreNotCalledADraft() {
        let dialog = MailboxHoldNotice.annotated(recheck("dialog"))
        XCTAssertTrue(dialog.contains("held: recipient is answering a question"))
        XCTAssertFalse(dialog.contains("has a draft"))

        let unknown = MailboxHoldNotice.annotated(recheck("unknown_prompt"))
        XCTAssertTrue(unknown.contains("held: recipient prompt is unreadable"))
        XCTAssertFalse(unknown.contains("has a draft"))

        let stranded = MailboxHoldNotice.annotated(recheck("stranded"))
        XCTAssertTrue(stranded.contains("held: c11's doorbell line was typed and has not been taken yet"))
        XCTAssertFalse(stranded.contains("has a draft"))
    }

    func testSkippedDraftIsNamedAndASubmittedRingIsNot() {
        let skipped = MailboxDispatchLog.serialize(
            event: .handler(
                id: "A",
                recipient: "watcher",
                handler: "stdin",
                outcome: .doorbellSkipped,
                bytes: nil,
                elapsedMs: nil,
                reason: "draft"
            ),
            at: Date(timeIntervalSince1970: 0)
        )
        XCTAssertTrue(MailboxHoldNotice.annotated(skipped).contains("held: recipient has a draft"))

        let rung = MailboxDispatchLog.serialize(
            event: .handler(
                id: "A",
                recipient: "watcher",
                handler: "stdin",
                outcome: .doorbell,
                bytes: 40,
                elapsedMs: nil,
                reason: "submitted"
            ),
            at: Date(timeIntervalSince1970: 0)
        )
        XCTAssertFalse(MailboxHoldNotice.annotated(rung).contains("held:"))
    }

    func testPanelLineIsOnlyTheDraftCount() {
        XCTAssertNil(MailboxHoldNotice.panelLine(count: 0))
        XCTAssertEqual(MailboxHoldNotice.panelLine(count: 1), "1 message held behind your draft")
        XCTAssertEqual(MailboxHoldNotice.panelLine(count: 3), "3 messages held behind your draft")
        XCTAssertNil(MailboxHoldNotice.draftHoldCount(relook: nil, queued: 3))
        XCTAssertEqual(MailboxHoldNotice.draftHoldCount(relook: "draft", queued: 3), 3)
        XCTAssertEqual(MailboxHoldNotice.draftHoldCount(relook: "dialog", queued: 3), 0)
        XCTAssertEqual(MailboxHoldNotice.draftHoldCount(relook: "unknown_prompt", queued: 3), 0)
        XCTAssertEqual(MailboxHoldNotice.draftHoldCount(relook: "stranded", queued: 2), 0)
    }

    /// A tail read can split a line. The sentence appears once the line completes,
    /// and not before. This does not touch a composer.
    func testTailChunkNamesTheHoldWhenTheLineCompletes() {
        let line = recheck("draft")
        let split = line.index(line.startIndex, offsetBy: 12)
        var pending = ""
        let first = MailboxHoldNotice.annotateChunk(String(line[..<split]), pending: pending)
        XCTAssertEqual(first.shown, "")
        pending = first.pending
        let rest = MailboxHoldNotice.annotateChunk(String(line[split...]), pending: pending)
        XCTAssertTrue(rest.shown.contains("held: recipient has a draft"))
        XCTAssertTrue(rest.pending.isEmpty)
    }

    /// The cell label and the drawer banner say how many are held. A question
    /// or an unreadable prompt leaves the count at zero, so neither says draft.
    func testCellAndDrawerTextNameOnlyADraftHold() {
        XCTAssertEqual(
            MailboxHoldCopy.cellAccessibility(unread: 1, received: 1, heldBehindDraft: 1),
            "Mailbox, 1 unread, 1 received. 1 message held behind your draft"
        )
        XCTAssertEqual(
            MailboxHoldCopy.cellAccessibility(unread: 3, received: 3, heldBehindDraft: 3),
            "Mailbox, 3 unread, 3 received. 3 messages held behind your draft"
        )
        XCTAssertEqual(
            MailboxHoldCopy.cellHelp(
                linesBeforeHold: ["1 unread: the agent has not taken them yet", "1 received"],
                heldBehindDraft: 1
            ),
            [
                "1 unread: the agent has not taken them yet",
                "1 received",
                "1 message held behind your draft",
            ]
        )
        XCTAssertEqual(
            MailboxHoldCopy.drawerBanner(heldBehindDraft: 1),
            "1 message held behind your draft"
        )
        XCTAssertEqual(
            MailboxHoldCopy.drawerBanner(heldBehindDraft: 3),
            "3 messages held behind your draft"
        )
        XCTAssertFalse(
            MailboxHoldCopy.cellAccessibility(unread: 1, received: 1, heldBehindDraft: 0)
                .contains("held behind")
        )
        XCTAssertNil(MailboxHoldCopy.drawerBanner(heldBehindDraft: 0))
        XCTAssertFalse(
            MailboxHoldCopy.cellHelp(linesBeforeHold: ["1 received"], heldBehindDraft: 0)
                .joined(separator: "\n")
                .contains("held behind")
        )
    }

    /// C11-774: the cell's help and the drawer say why mail waits, in one line, from the doorbell's own reason.
    func testCellAndDrawerSayWhyMailWaits() {
        let now = Date()
        let since = now.addingTimeInterval(-60)
        let at = MailboxReceiptStatus.Clock(now: now, timeZone: .current).short(since)
        func line(_ code: String, since: Date? = nil, draft: Int = 0, unread: Int = 1) -> String {
            MailboxHoldCopy.drawerLine(unread: unread, heldBehindDraft: draft, wait: .init(code: code, since: since), now: now)
        }
        XCTAssertEqual(line("journal_turn", since: since), "Waiting: the agent is mid-turn (since \(at))")
        XCTAssertEqual(line("working_edge"), "Waiting: the agent is mid-turn")
        XCTAssertEqual(line("draft"), "Waiting: unsent text is in the agent's input box")
        XCTAssertEqual(line("dialog", since: since), "Waiting: a question is open")
        XCTAssertEqual(line("draft", draft: 2), "2 messages held behind your draft", "one line, the counted one")
        XCTAssertEqual(line("operator_active"), MailboxReceiptStatus.waitText(
            code: "operator_active", since: nil, clock: .init(now: now, timeZone: .current)))
        XCTAssertEqual(line("journal_turn", unread: 0), "No mail waiting")
        XCTAssertEqual(MailboxHoldCopy.drawerLine(unread: 1, heldBehindDraft: 0), "Unread: the agent has not taken it yet")
        XCTAssertEqual(MailboxHoldCopy.cellHelp(linesBeforeHold: ["1 received"], heldBehindDraft: 0,
                                                wait: .init(code: "dialog", since: nil), now: now),
                       ["1 received", "Waiting: a question is open"])

        // The cell shows a reason recorded before it existed, and taking the last unread mail ends it.
        let store = MailboxBadgeStore(mailboxesRoot: { _ in nil })
        let panel = UUID()
        store.setWait(panelId: panel, .init(code: "dialog", since: nil))
        let model = store.modelForPanel(panel)
        XCTAssertEqual(model.wait?.code, "dialog")
        model.apply(MailboxPanelMail.Summary(unread: 1, received: 1), now: now)
        store.setWait(panelId: panel, .init(code: "journal_turn", since: since))
        XCTAssertEqual(model.wait?.code, "journal_turn")
        model.apply(.empty, now: now)
        XCTAssertNil(model.wait)
    }

    /// Draft, then the operator submits and the agent is working, then recv.
    /// A closed gate and a receipt of the last unread message clear the hold.
    /// A quiet-window defer is not a look, so it leaves the hold alone.
    /// Nothing here types into a composer.
    func testClosedGateAndReceiptClearAHoldAndAQuietWindowDoesNot() {
        XCTAssertEqual(
            MailboxHoldNotice.draftHoldCount(relook: "draft", queuedIds: ["B"], coveredIds: []),
            1
        )
        XCTAssertEqual(MailboxHoldNotice.holdAfterClosedGate(), 0)
        XCTAssertNil(MailboxHoldNotice.draftHoldCount(relook: nil, queuedIds: ["B"], coveredIds: []))
        XCTAssertNil(MailboxHoldNotice.draftHoldCount(relook: nil, queued: 1))
        XCTAssertEqual(MailboxHoldNotice.holdAfterReceipt(unread: 0), 0)
        XCTAssertNil(MailboxHoldNotice.holdAfterReceipt(unread: 1))
    }

    /// Envelope A was already rung. B is the one behind the draft. C arrives,
    /// then a held envelope leaves. Covered ids stay unread and are not counted.
    func testCoveredInvitationIsNotHeld() {
        let covered: Set<String> = ["A"]
        XCTAssertEqual(
            MailboxHoldNotice.draftHoldCount(
                relook: "draft",
                queuedIds: ["A", "B"],
                coveredIds: covered
            ),
            1
        )
        XCTAssertEqual(
            MailboxHoldNotice.draftHoldCount(
                relook: "draft",
                queuedIds: ["A", "B", "C"],
                coveredIds: covered
            ),
            2
        )
        XCTAssertEqual(
            MailboxHoldNotice.draftHoldCount(
                relook: "draft",
                queuedIds: ["A", "C"],
                coveredIds: covered
            ),
            1
        )
        XCTAssertEqual(
            MailboxHoldNotice.uncoveredCount(queuedIds: ["A"], coveredIds: covered),
            0
        )
        XCTAssertEqual(
            MailboxHoldNotice.draftHoldCount(
                relook: "draft",
                queuedIds: ["A"],
                coveredIds: covered
            ),
            0
        )
    }

    /// A stranded doorbell line is a draft to the decision and stranded on
    /// both printed rows. The plan still leaves arrival as draft; the reported
    /// reason is what trace shows.
    func testStrandedSkipAndRecheckAreNotCalledADraft() {
        let plan = MailboxDoorbellSequence.plan(
            decision: .skip(reason: "draft"),
            attempts: [],
            now: Date(timeIntervalSince1970: 0),
            busyExhausted: false,
            strandedDoorbell: true
        )
        guard case .keep(let arrivalReason) = plan.arrival else {
            XCTFail("a stranded draft stays a keep")
            return
        }
        XCTAssertEqual(arrivalReason, "draft")
        XCTAssertEqual(plan.relook, "stranded")
        let reported = MailboxHoldNotice.loggedSkipReason(
            decisionReason: arrivalReason,
            relook: plan.relook
        )
        XCTAssertEqual(reported, "stranded")

        let skipped = MailboxDispatchLog.serialize(
            event: .handler(
                id: "A",
                recipient: "watcher",
                handler: "stdin",
                outcome: .doorbellSkipped,
                bytes: nil,
                elapsedMs: nil,
                reason: reported
            ),
            at: Date(timeIntervalSince1970: 0)
        )
        let recheck = MailboxDispatchLog.serialize(
            event: .doorbellRecheck(id: "A", recipient: "watcher", reason: plan.relook ?? "", nextMs: 5_000),
            at: Date(timeIntervalSince1970: 0)
        )
        let shown = MailboxHoldNotice.traceText(lines: [skipped, recheck], jsonOutput: false)
        XCTAssertFalse(shown.contains("has a draft"))
        XCTAssertEqual(
            shown.components(separatedBy: "held: c11's doorbell line was typed and has not been taken yet").count - 1,
            2
        )
        XCTAssertEqual(
            MailboxHoldNotice.sentence(outcome: "doorbell_skipped", reason: reported),
            "held: c11's doorbell line was typed and has not been taken yet"
        )
        XCTAssertEqual(
            MailboxHoldNotice.sentence(outcome: "doorbell_recheck", reason: plan.relook ?? ""),
            "held: c11's doorbell line was typed and has not been taken yet"
        )
    }

    /// `--json` trace and tail stay one JSON object per line. Human output
    /// still names the hold. The CLI prints through these two functions.
    func testJsonTraceAndTailStayOneObjectPerLine() throws {
        let line = recheck("draft")
        let json = MailboxHoldNotice.traceText(lines: [line], jsonOutput: true)
        let jsonLines = json.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(jsonLines.count, 1)
        for row in jsonLines {
            let object = try JSONSerialization.jsonObject(with: Data(row.utf8))
            XCTAssertNotNil(object as? [String: Any])
            XCTAssertFalse(row.contains("held:"))
        }
        XCTAssertFalse(json.contains("held:"))

        let human = MailboxHoldNotice.traceText(lines: [line], jsonOutput: false)
        XCTAssertTrue(human.contains("held: recipient has a draft"))

        let split = line.index(line.startIndex, offsetBy: 12)
        let first = MailboxHoldNotice.annotateChunk(
            String(line[..<split]),
            pending: "",
            jsonOutput: true
        )
        XCTAssertEqual(first.shown, "")
        let rest = MailboxHoldNotice.annotateChunk(
            String(line[split...]),
            pending: first.pending,
            jsonOutput: true
        )
        XCTAssertFalse(rest.shown.contains("held:"))
        XCTAssertTrue(rest.pending.isEmpty)
        let parsed = try JSONSerialization.jsonObject(with: Data(rest.shown.dropLast().utf8))
        XCTAssertNotNil(parsed as? [String: Any])

        let named = MailboxHoldNotice.annotateChunk(line, pending: "", jsonOutput: false)
        XCTAssertTrue(named.shown.contains("held: recipient has a draft"))
    }

    /// The existing draft guard: a recognized draft is a skip, so nothing is typed.
    func testNamingADraftDoesNotAdmitARing() {
        var draft = MailboxDoorbell.Input()
        draft.prompt = .draft
        XCTAssertEqual(MailboxDoorbell.decide(draft), .skip(reason: "draft"))
        let shown = MailboxHoldNotice.annotated(recheck("draft"))
        XCTAssertFalse(shown.contains("send-key"))
        XCTAssertTrue(shown.contains("held: recipient has a draft"))
    }
}
