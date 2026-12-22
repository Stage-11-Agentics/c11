import Darwin
import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

/// C11-550: `c11 mailbox status <id>` builds sent, delivered and read per
/// recipient from the dispatch log and the recipient's inbox files.
final class MailboxReceiptStatusTests: XCTestCase {

    private var root: URL!
    private var workspacesRoot: URL!
    private let workspace = UUID()
    private let recipient = UUID()
    private let other = UUID()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("receipt-status-\(UUID().uuidString)", isDirectory: true)
        workspacesRoot = root.appendingPathComponent("workspaces", isDirectory: true)
        try FileManager.default.createDirectory(at: mailboxes(workspace), withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Fixtures

    private func mailboxes(_ workspace: UUID) -> URL {
        workspacesRoot
            .appendingPathComponent(workspace.uuidString, isDirectory: true)
            .appendingPathComponent(MailboxLayout.mailboxesDirectoryName, isDirectory: true)
    }

    private var logURL: URL { mailboxes(workspace).appendingPathComponent(MailboxLayout.dispatchLogFileName) }

    private func inbox(_ panel: UUID) -> URL {
        mailboxes(workspace).appendingPathComponent(MailboxLayout.inboxDirectoryName(panelId: panel), isDirectory: true)
    }

    private func line(_ event: MailboxDispatchLog.Event, _ at: Date) -> String {
        MailboxDispatchLog.serialize(event: event, at: at)
    }

    private func stdin(_ id: String, _ outcome: MailboxDispatchLog.HandlerOutcome, _ reason: String?,
                       route: String? = nil, panel: UUID? = nil, name: String = "lead") -> MailboxDispatchLog.Event {
        .handler(id: id, recipient: name, handler: "stdin", outcome: outcome, bytes: nil, elapsedMs: nil,
                 reason: reason, route: route, recipientPanel: panel ?? recipient)
    }

    /// The rows every dispatched envelope gets, to one recipient panel.
    private func dispatched(_ id: String, at: Date, panels: [(UUID, String)]? = nil) -> [String] {
        let targets = panels ?? [(recipient, "lead")]
        var rows = [
            line(.received(id: id, from: "owner", to: "lead", topic: "plan"), at),
            line(.resolved(id: id, recipients: targets.map(\.1)), at),
        ]
        for (panel, name) in targets {
            rows.append(line(.copied(id: id, recipient: name, recipientPanel: panel), at))
        }
        return rows
    }

    private func writeLog(_ lines: [String]) throws {
        try lines.joined().write(to: logURL, atomically: true, encoding: .utf8)
    }

    private func deliverFile(_ id: String, to panel: UUID, read: Bool) throws {
        let dir = read ? MailboxDrain.readURL(inbox: inbox(panel)) : inbox(panel)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dir.appendingPathComponent(MailboxLayout.envelopeFilename(id: id)))
    }

    private func status(_ id: String) throws -> MailboxReceiptStatus.Report {
        try MailboxReceiptStatus.status(id: id, workspacesRoot: workspacesRoot)
    }

    private func newId(_ at: Date) -> String { MailboxULID.make(now: at) }

    // MARK: - C11H-304, C11H-305: a panel with no screen, and why a line was not taken

    /// C11H-305: the stranded row carries why the line was not taken; status keeps it through the looks that
    /// follow (which carry no why), and says it in words and in JSON.
    func testAStrandedLineSaysWhyItWasNotTaken() throws {
        let zone = TimeZone(identifier: "America/Los_Angeles")!
        let now = Date()
        let sent = now.addingTimeInterval(-90)
        let id = newId(sent)
        let stranded = MailboxDispatchLog.Event.handler(id: id, recipient: "lead", handler: "stdin",
            outcome: .doorbellSkipped, bytes: nil, elapsedMs: nil, reason: "stranded", recipientPanel: recipient,
            why: "no_turn_start")
        let look = MailboxDispatchLog.Event.doorbellRecheck(id: id, recipient: "lead", reason: "stranded",
            nextMs: 5000, recipientPanel: recipient)
        try writeLog(dispatched(id, at: sent) + [line(stdin(id, .doorbell, "started"), sent), line(stranded, sent),
                                                 line(look, sent)])
        try deliverFile(id, to: recipient, read: false)
        let report = try status(id)
        let row = try XCTUnwrap(report.recipients.first)
        XCTAssertEqual(row.delivery, .held)
        XCTAssertEqual(row.deliveryDetail, "no_turn_start", "the look after the row keeps its why")
        let text = report.humanText(now: now, timeZone: zone)
        XCTAssertTrue(text.contains("delivered  no, held: the doorbell line was typed but the agent did not take it (its turn did not start)"), text)
        let json = try XCTUnwrap((report.jsonObject(timeZone: zone, now: now)["recipients"] as? [[String: Any]])?.first)
        XCTAssertEqual(json["delivered"] as? Bool, false)
        XCTAssertEqual(json["delivery_detail"] as? String, "no_turn_start")
        XCTAssertEqual(json["wait_reason"] as? String, "stranded")
    }

    /// C11-710: a ring at a paused panel is a hold with its own name, not a failed ring, and status says so. Once
    /// c11 has cleared its own line the mail is not held by anything: it waits for the agent's next idle.
    func testAPausedPanelIsHeldByNameAndAClearedLineWaitsForTheNextIdle() throws {
        let zone = TimeZone(identifier: "America/Los_Angeles")!
        let now = Date()
        let sent = now.addingTimeInterval(-40)
        let id = newId(sent)
        let cut = MailboxDispatchLog.Event.handler(id: id, recipient: "lead", handler: "stdin",
            outcome: .doorbellSkipped, bytes: nil, elapsedMs: nil, reason: "stranded", recipientPanel: recipient,
            why: "return_cut")
        let paused = MailboxDispatchLog.Event.doorbellRecheck(id: id, recipient: "lead", reason: "input_paused",
            nextMs: 5000, recipientPanel: recipient)
        try writeLog(dispatched(id, at: sent) + [line(stdin(id, .doorbell, "started"), sent), line(cut, sent)])
        try deliverFile(id, to: recipient, read: false)
        var report = try status(id)
        XCTAssertEqual(report.recipients.first?.delivery, .held)
        XCTAssertTrue(report.humanText(now: now, timeZone: zone)
            .contains("held: the doorbell line was typed but the agent did not take it (its Return was not sent)"))

        try writeLog(dispatched(id, at: sent) + [line(stdin(id, .doorbell, "started"), sent), line(cut, sent),
            line(stdin(id, .doorbellSkipped, "input_paused"), sent), line(paused, sent)])
        report = try status(id)
        XCTAssertEqual(report.recipients.first?.delivery, .held)
        let text = report.humanText(now: now, timeZone: zone)
        XCTAssertTrue(text.contains("delivered  no, held: the panel's input is paused after an interrupted write; c11 looks again when the pause lifts"), text)
        var json = try XCTUnwrap((report.jsonObject(timeZone: zone, now: now)["recipients"] as? [[String: Any]])?.first)
        XCTAssertEqual(json["wait_reason"] as? String, "input_paused")

        let cleared = MailboxDispatchLog.Event.doorbellRecheck(id: id, recipient: "lead", reason: "line_cleared",
            nextMs: 500, recipientPanel: recipient)
        try writeLog(dispatched(id, at: sent) + [line(stdin(id, .doorbell, "started"), sent), line(cut, sent),
                                                 line(cleared, sent)])
        report = try status(id)
        XCTAssertEqual(report.recipients.first?.delivery, .pending, "nothing holds the mail once the line is cleared")
        json = try XCTUnwrap((report.jsonObject(timeZone: zone, now: now)["recipients"] as? [[String: Any]])?.first)
        XCTAssertEqual(json["wait_reason"] as? String, "waiting_for_idle")
        XCTAssertNil(json["delivery_detail"] as? String, "the why of the cut belongs to a line that is gone")
        XCTAssertNil(MailboxHoldNotice.sentence(outcome: "doorbell_recheck", reason: "line_cleared"),
                     "a cleared line is not a hold")
    }

    /// C11-748: once c11 has stopped acting on its own doorbell line (three Returns the agent never took, or a
    /// clear it could not confirm), the hold says so by name in `mailbox status`, in the trace and in fleet's
    /// `mailbox_unread.reason`.
    func testAStrandedLineC11GaveUpOnIsHeldByName() throws {
        let zone = TimeZone(identifier: "America/Los_Angeles")!
        let now = Date()
        let sent = now.addingTimeInterval(-90)
        let id = newId(sent)
        let cut = MailboxDispatchLog.Event.handler(id: id, recipient: "lead", handler: "stdin",
            outcome: .doorbellSkipped, bytes: nil, elapsedMs: nil, reason: "stranded", recipientPanel: recipient,
            why: "no_turn_start")
        let gaveUp = MailboxDispatchLog.Event.doorbellRecheck(id: id, recipient: "lead", reason: "stranded_unrecovered",
            nextMs: 60_000, recipientPanel: recipient)
        try writeLog(dispatched(id, at: sent) + [line(stdin(id, .doorbell, "started"), sent), line(cut, sent),
            line(stdin(id, .doorbellSkipped, "stranded_unrecovered"), sent), line(gaveUp, sent)])
        try deliverFile(id, to: recipient, read: false)
        let report = try status(id)
        XCTAssertEqual(report.recipients.first?.delivery, .held)
        XCTAssertEqual(report.recipients.first?.deliveryReason, "stranded_unrecovered")
        let sentence = "held: c11 could not get its doorbell line taken or cleared and has stopped trying; press Return in the panel or clear its composer"
        let text = report.humanText(now: now, timeZone: zone)
        XCTAssertTrue(text.contains("delivered  no, " + sentence), text)
        let json = try XCTUnwrap((report.jsonObject(timeZone: zone, now: now)["recipients"] as? [[String: Any]])?.first)
        XCTAssertEqual(json["wait_reason"] as? String, "stranded_unrecovered")
        XCTAssertEqual(json["wait_reason_text"] as? String, sentence)
        XCTAssertNil(json["delivery_detail"] as? String, "the why belongs to the Return that was not taken")
        // The skip row alone names it too, before any re-look row.
        try writeLog(dispatched(id, at: sent) + [line(stdin(id, .doorbell, "started"), sent), line(cut, sent),
            line(stdin(id, .doorbellSkipped, "stranded_unrecovered"), sent)])
        XCTAssertEqual(try status(id).recipients.first?.delivery, .held)
        XCTAssertEqual(try status(id).recipients.first?.waitReason, "stranded_unrecovered")
        // The trace prints the sentence under the row.
        XCTAssertEqual(MailboxHoldNotice.sentence(outcome: "doorbell_recheck", reason: "stranded_unrecovered"), sentence)
        // `fleet --json` names it the same way.
        let field = try XCTUnwrap(FleetSnapshot.unreadField(count: 1, oldestAt: sent, now: now,
            formatter: ISO8601DateFormatter(), waitCode: "stranded_unrecovered") as? [String: Any])
        XCTAssertEqual(field["reason"] as? String, "stranded_unrecovered")
        XCTAssertEqual(field["reason_text"] as? String, sentence)
    }

    /// C11H-304: a panel with no screen is held under a name that says why (its agent has not reported idle, or
    /// its composer cannot be read), not as a prompt c11 cannot read; a later delivery clears the detail.
    func testAHeadlessHoldIsNamedAndADeliveryClearsIt() throws {
        let zone = TimeZone(identifier: "America/Los_Angeles")!
        let now = Date()
        let sent = now.addingTimeInterval(-30)
        let id = newId(sent)
        try writeLog(dispatched(id, at: sent) + [line(stdin(id, .doorbellSkipped, "headless_status"), sent)])
        try deliverFile(id, to: recipient, read: false)
        var report = try status(id)
        XCTAssertEqual(report.recipients.first?.delivery, .held)
        XCTAssertTrue(report.humanText(now: now, timeZone: zone)
            .contains("delivered  no, held: the panel has no screen and hc does not report its agent idle"))
        let unread = newId(sent.addingTimeInterval(1))
        try writeLog(dispatched(unread, at: sent) + [line(stdin(unread, .doorbellSkipped, "composer_unread"), sent)])
        try deliverFile(unread, to: recipient, read: false)
        let held = try status(unread)
        XCTAssertEqual(held.recipients.first?.delivery, .held)
        XCTAssertTrue(held.humanText(now: now, timeZone: zone)
            .contains("delivered  no, held: the panel has no screen and c11 could not read its composer; it reads it again shortly"))
        let stranded = MailboxDispatchLog.Event.handler(id: id, recipient: "lead", handler: "stdin",
            outcome: .doorbellSkipped, bytes: nil, elapsedMs: nil, reason: "stranded", recipientPanel: recipient,
            why: "no_turn_start")
        try writeLog(dispatched(id, at: sent) + [line(stranded, sent), line(stdin(id, .doorbell, "submitted"), now)])
        report = try status(id)
        XCTAssertEqual(report.recipients.first?.delivery, .delivered)
        XCTAssertNil(report.recipients.first?.deliveryDetail)
    }

    // MARK: - C11H-237: how long and why mail is pending

    /// A closed gate names its cause: the journal turn open since 21:43. The
    /// queue row after the skip keeps it; status says it in plain words with
    /// the pending duration, and `--json` adds the fields without a body.
    func testAJournalHeldEnvelopeShowsPendingDurationAndTheOpenTurn() throws {
        let zone = TimeZone(identifier: "America/Los_Angeles")!
        let now = Date()
        let sent = now.addingTimeInterval(-18 * 60 - 5)
        let opened = now.addingTimeInterval(-36 * 60)
        let id = newId(sent)
        let skip = MailboxDispatchLog.Event.handler(id: id, recipient: "lead", handler: "stdin", outcome: .doorbellSkipped,
            bytes: nil, elapsedMs: nil, reason: "gate_closed", recipientPanel: recipient,
            hold: "journal_turn", holdSince: opened)
        try writeLog(dispatched(id, at: sent) + [line(skip, sent), line(stdin(id, .buffered, nil), sent)])
        try deliverFile(id, to: recipient, read: false)

        let report = try status(id)
        let row = try XCTUnwrap(report.recipients.first)
        XCTAssertEqual(row.delivery, .pending)
        XCTAssertEqual(row.waitReason, "journal_turn", "the queue row keeps the skip's reason")
        XCTAssertEqual(row.waitSince.map { Int($0.timeIntervalSince1970) }, Int(opened.timeIntervalSince1970))

        let clock = MailboxReceiptStatus.Clock(now: now, timeZone: zone)
        let text = report.humanText(now: now, timeZone: zone)
        XCTAssertTrue(text.contains("delivered  no, pending 18m: the agent's journal shows a turn open since \(clock.short(opened))"),
                      text)

        let json = try XCTUnwrap((report.jsonObject(timeZone: zone, now: now)["recipients"] as? [[String: Any]])?.first)
        XCTAssertEqual(json["wait_reason"] as? String, "journal_turn")
        XCTAssertEqual(Double(json["pending_seconds"] as? Int ?? 0), Double(18 * 60 + 5), accuracy: 1,
                       "the ULID keeps milliseconds; the log row rounds them")
        XCTAssertNotNil(json["pending_since"] as? String)
        XCTAssertNotNil(json["wait_since"] as? String)
        XCTAssertEqual(json["wait_reason_text"] as? String,
                       "the agent's journal shows a turn open since \(clock.short(opened))")
        XCTAssertNil(json["body"], "status never carries a body")
    }

    /// A closed gate held by the remote core's word says so in plain words.
    func testACoreWorkingHoldNamesTheMachinesWord() throws {
        let zone = TimeZone(identifier: "America/Los_Angeles")!
        // 5m30s, not an exact 5m. The dispatch log keeps milliseconds, so a
        // send time of exactly 300s ago can round later and the status reads "4m".
        let now = Date()
        let sent = now.addingTimeInterval(-(5 * 60 + 30))
        let id = newId(sent)
        let skip = MailboxDispatchLog.Event.handler(id: id, recipient: "lead", handler: "stdin", outcome: .doorbellSkipped,
            bytes: nil, elapsedMs: nil, reason: "gate_closed", recipientPanel: recipient,
            hold: "core_working", holdSince: sent)
        try writeLog(dispatched(id, at: sent) + [line(skip, sent), line(stdin(id, .buffered, nil), sent)])
        try deliverFile(id, to: recipient, read: false)
        let report = try status(id)
        XCTAssertEqual(report.recipients.first?.waitReason, "core_working")
        let clock = MailboxReceiptStatus.Clock(now: now, timeZone: zone)
        let text = report.humanText(now: now, timeZone: zone)
        XCTAssertTrue(text.contains("pending 5m: the terminal's machine reports the agent working since \(clock.short(sent))"),
                      text)
    }

    /// C11-751: mail held under an open dialog, then the dialog is answered and the turn goes on. Status
    /// stops naming the dialog and names the turn in progress, as fleet does.
    func testAnAnsweredDialogLeavesATurnInProgress() throws {
        let t = Date().addingTimeInterval(-600)
        let id = newId(t)
        let answered = MailboxDispatchLog.Event.handler(id: id, recipient: "lead", handler: "stdin", outcome: .doorbellSkipped,
            bytes: nil, elapsedMs: nil, reason: "gate_closed", recipientPanel: recipient,
            hold: "journal_turn", holdSince: t.addingTimeInterval(120))
        // The rows an arrival under an open dialog writes: the skip, its first re-look, then the queue row.
        // No further row follows while the dialog stays open.
        let relook = MailboxDispatchLog.Event.doorbellRecheck(id: id, recipient: "lead", reason: "dialog",
            nextMs: 5000, recipientPanel: recipient, hold: nil, holdSince: nil)
        let arrival = [line(stdin(id, .doorbellSkipped, "dialog"), t), line(relook, t), line(stdin(id, .buffered, nil), t)]
        try writeLog(dispatched(id, at: t) + arrival)
        try deliverFile(id, to: recipient, read: false)
        var row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .held, "the queue row does not hide the dialog")
        XCTAssertEqual(row.waitReason, "dialog")
        XCTAssertTrue(try status(id).humanText(now: Date(), timeZone: TimeZone(identifier: "America/Los_Angeles")!)
            .contains("held"))

        try writeLog(dispatched(id, at: t) + arrival + [line(answered, t.addingTimeInterval(120))])
        row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .pending)
        XCTAssertEqual(row.waitReason, "journal_turn")
        // Any other hold reads as it did: the queue row after it is the mail waiting for an idle prompt, and
        // the row of the turn that then begins names that turn.
        let draft = MailboxDispatchLog.Event.doorbellRecheck(id: id, recipient: "lead", reason: "draft",
            nextMs: 5000, recipientPanel: recipient, hold: nil, holdSince: nil)
        let drafted = [line(stdin(id, .doorbellSkipped, "draft"), t), line(draft, t), line(stdin(id, .buffered, nil), t)]
        try writeLog(dispatched(id, at: t) + drafted)
        row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .pending)
        XCTAssertEqual(row.waitReason, "waiting_for_idle")
        try writeLog(dispatched(id, at: t) + drafted + [line(answered, t.addingTimeInterval(120))])
        row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .pending)
        XCTAssertEqual(row.waitReason, "journal_turn")
    }

    /// The journal turn closed and the doorbell looked again: that is the
    /// reason until the look's own rows say more; a ring clears it.
    func testATurnCloseRecheckThenARingClearsTheWait() throws {
        let t = Date().addingTimeInterval(-120)
        let id = newId(t)
        let recheck = MailboxDispatchLog.Event.doorbellRecheck(id: id, recipient: "lead", reason: "journal_turn_closed",
            nextMs: 0, recipientPanel: recipient, hold: "journal_turn", holdSince: t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbellSkipped, "gate_closed"), t),
            line(stdin(id, .buffered, nil), t),
            line(recheck, t.addingTimeInterval(60)),
        ])
        try deliverFile(id, to: recipient, read: false)
        var row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .pending, "a turn-close look is not a composer hold")
        XCTAssertEqual(row.waitReason, "journal_turn_closed")

        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbellSkipped, "gate_closed"), t),
            line(recheck, t.addingTimeInterval(60)),
            line(stdin(id, .doorbell, "started", route: "typed"), t.addingTimeInterval(61)),
            line(stdin(id, .doorbell, "submitted", route: "typed"), t.addingTimeInterval(61)),
        ])
        row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .delivered)
        XCTAssertNil(row.waitReason)
        let json = try XCTUnwrap((try status(id).jsonObject()["recipients"] as? [[String: Any]])?.first)
        XCTAssertTrue(json["wait_reason"] is NSNull)
        XCTAssertTrue(json["pending_seconds"] is NSNull)
    }

    /// An older row with no hold keeps today's wording.
    func testAGateClosedRowWithoutAHoldStillReadsAsWaitingForIdle() throws {
        let now = Date()
        let t = now.addingTimeInterval(-90)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [line(stdin(id, .buffered, nil), t)])
        try deliverFile(id, to: recipient, read: false)
        let row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.waitReason, "waiting_for_idle")
        XCTAssertTrue(try status(id).humanText(now: now).contains("pending 1m: waiting for the agent's next idle prompt"))

        // A `gate_closed` skip from before holds were logged reads the same, not "held: gate_closed".
        try writeLog(dispatched(id, at: t) + [line(stdin(id, .doorbellSkipped, "gate_closed"), t),
                                               line(stdin(id, .buffered, nil), t)])
        XCTAssertEqual(try XCTUnwrap(try status(id).recipients.first).waitReason, "gate_closed")
        let text = try status(id).humanText(now: now)
        XCTAssertTrue(text.contains("pending 1m: waiting for the agent's next idle prompt"), text)
        XCTAssertFalse(text.contains("gate_closed"), text)
    }

    /// `fleet --json` names the oldest unread's reason the same way.
    func testFleetUnreadCarriesTheWaitReason() throws {
        let now = Date()
        let formatter = ISO8601DateFormatter()
        let field = try XCTUnwrap(FleetSnapshot.unreadField(count: 2, oldestAt: now.addingTimeInterval(-60), now: now,
            formatter: formatter, waitCode: "journal_turn", waitSince: now.addingTimeInterval(-600)) as? [String: Any])
        XCTAssertEqual(field["reason"] as? String, "journal_turn")
        XCTAssertNotNil(field["reason_since"] as? String)
        XCTAssertTrue((field["reason_text"] as? String)?.hasPrefix("the agent's journal shows a turn open since") == true)
        let empty = try XCTUnwrap(FleetSnapshot.unreadField(count: 0, oldestAt: nil, now: now, formatter: formatter,
            waitCode: "journal_turn", waitSince: now) as? [String: Any])
        XCTAssertTrue(empty["reason"] is NSNull, "no unread mail, no reason")
    }

    // MARK: - Scenario 2: native, typed, held

    func testNativeRouteDeliveryShowsDeliveredWithItsRoute() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbell, "started", route: "claude_inbox"), t.addingTimeInterval(1)),
            line(stdin(id, .doorbell, "submitted", route: "claude_inbox"), t.addingTimeInterval(2)),
        ])
        try deliverFile(id, to: recipient, read: false)

        let report = try status(id)
        XCTAssertEqual(report.state, .sent)
        XCTAssertEqual(report.recipients.count, 1)
        let row = try XCTUnwrap(report.recipients.first)
        XCTAssertEqual(row.panelId, recipient)
        XCTAssertEqual(row.delivery, .delivered)
        XCTAssertEqual(row.deliveryRoute, "claude_inbox")
        XCTAssertEqual(row.read, .unread)
        XCTAssertNotNil(row.sentAt)
        XCTAssertEqual(row.deliveredAt.map { Int($0.timeIntervalSince(t).rounded()) }, 2)
    }

    func testTypedRouteDeliveryShowsDelivered() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .buffered, nil), t),
            line(stdin(id, .doorbell, "started", route: "typed"), t.addingTimeInterval(1)),
            line(stdin(id, .doorbell, "submitted", route: "typed"), t.addingTimeInterval(1)),
        ])
        try deliverFile(id, to: recipient, read: false)
        let row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .delivered)
        XCTAssertEqual(row.deliveryRoute, "typed")
    }

    func testDraftHoldIsHeldNeverDelivered() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .buffered, nil), t),
            line(stdin(id, .doorbellSkipped, "draft"), t.addingTimeInterval(1)),
            line(.doorbellRecheck(id: id, recipient: "lead", reason: "draft", nextMs: 5_000, recipientPanel: recipient),
                 t.addingTimeInterval(6)),
        ])
        try deliverFile(id, to: recipient, read: false)
        let report = try status(id)
        let row = try XCTUnwrap(report.recipients.first)
        XCTAssertEqual(row.delivery, .held)
        XCTAssertEqual(row.deliveryReason, "draft")
        XCTAssertNil(row.deliveredAt)
        XCTAssertEqual(report.jsonObject()["recipients"].flatMap { ($0 as? [[String: Any]])?.first?["delivered"] as? Bool }, false)
        XCTAssertTrue(report.humanText().contains("held: recipient has a draft"), report.humanText())
    }

    /// Claude's chooser: the native invitation is never confirmed and the typed
    /// fallback finds a dialog. Held, not delivered and not failed.
    func testChooserHoldIsHeld() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbell, "started", route: "claude_inbox"), t.addingTimeInterval(1)),
            line(stdin(id, .doorbellFailed, "native_unconfirmed", route: "claude_inbox"), t.addingTimeInterval(3)),
        ])
        try deliverFile(id, to: recipient, read: false)
        var row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .held)
        XCTAssertEqual(row.deliveryReason, "unconfirmed")

        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbell, "started", route: "claude_inbox"), t.addingTimeInterval(1)),
            line(stdin(id, .doorbellFailed, "native_unconfirmed", route: "claude_inbox"), t.addingTimeInterval(3)),
            line(stdin(id, .doorbellSkipped, "dialog"), t.addingTimeInterval(4)),
        ])
        row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .held)
        XCTAssertEqual(row.deliveryReason, "dialog")
    }

    func testDeliveredSticksAfterLaterHoldRows() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbell, "submitted", route: "typed"), t.addingTimeInterval(1)),
            line(stdin(id, .doorbellSkipped, "draft"), t.addingTimeInterval(2)),
            line(stdin(id, .doorbellFailed, "pasted_not_submitted"), t.addingTimeInterval(3)),
        ])
        try deliverFile(id, to: recipient, read: false)
        XCTAssertEqual(try status(id).recipients.first?.delivery, .delivered)
    }

    // MARK: - Scenario 3: read is the recipient's own claim

    func testRecipientClaimIsRead() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbell, "submitted", route: "typed"), t.addingTimeInterval(1)),
            MailboxClaimLog.line(id: id, recipientPanel: recipient, byPanel: recipient, via: "recv", at: t.addingTimeInterval(5)),
        ])
        try deliverFile(id, to: recipient, read: true)
        let report = try status(id)
        let row = try XCTUnwrap(report.recipients.first)
        XCTAssertEqual(row.read, .read)
        XCTAssertEqual(row.claimedBy, recipient)
        XCTAssertEqual(row.readAt.map { Int($0.timeIntervalSince(t).rounded()) }, 5)
        let json = try XCTUnwrap((report.jsonObject()["recipients"] as? [[String: Any]])?.first)
        XCTAssertEqual(json["read"] as? Bool, true)
        XCTAssertEqual(json["read_state"] as? String, "read")
    }

    func testOtherPanelClaimIsTakenNotRead() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            MailboxClaimLog.line(id: id, recipientPanel: recipient, byPanel: other, via: "recv", at: t.addingTimeInterval(5)),
        ])
        try deliverFile(id, to: recipient, read: true)
        let report = try status(id)
        let row = try XCTUnwrap(report.recipients.first)
        XCTAssertEqual(row.read, .taken)
        XCTAssertEqual(row.claimedBy, other)
        XCTAssertNotEqual(row.delivery, .delivered, "another panel's drain is not a delivery to the recipient")
        XCTAssertEqual((report.jsonObject()["recipients"] as? [[String: Any]])?.first?["read"] as? Bool, false)
        XCTAssertTrue(report.humanText().contains("taken by panel \(other.uuidString.lowercased())"))
    }

    func testRecipientClaimWithoutRingCountsAsDelivered() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            MailboxClaimLog.line(id: id, recipientPanel: recipient, byPanel: recipient, via: "hook", at: t.addingTimeInterval(4)),
        ])
        try deliverFile(id, to: recipient, read: true)
        let row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .delivered)
        XCTAssertEqual(row.deliveryReason, "claim")

        // C11H-305: a stranded line the recipient then read is delivered, with no stranded why left over.
        let stranded = newId(t.addingTimeInterval(1))
        try writeLog(dispatched(stranded, at: t) + [
            line(.handler(id: stranded, recipient: "lead", handler: "stdin", outcome: .doorbellSkipped, bytes: nil,
                          elapsedMs: nil, reason: "stranded", recipientPanel: recipient, why: "no_turn_start"), t),
            MailboxClaimLog.line(id: stranded, recipientPanel: recipient, byPanel: recipient, via: "recv", at: t.addingTimeInterval(4)),
        ])
        try deliverFile(stranded, to: recipient, read: true)
        let claimed = try XCTUnwrap(try status(stranded).recipients.first)
        XCTAssertEqual(claimed.delivery, .delivered)
        XCTAssertNil(claimed.deliveryDetail)
        let json = try XCTUnwrap((try status(stranded).jsonObject()["recipients"] as? [[String: Any]])?.first)
        XCTAssertTrue(json["delivery_detail"] is NSNull)
    }

    func testClaimWithoutRowIsClaimedUnknown() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t))
        try deliverFile(id, to: recipient, read: true)
        XCTAssertEqual(try status(id).recipients.first?.read, .claimedUnknown)
    }

    func testCopyGoneFromBothPlacesIsGone() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t))
        XCTAssertEqual(try status(id).recipients.first?.read, .gone)
    }

    // MARK: - Broadcast and multi-recipient

    func testSameTitleFanOutTracksEachPanel() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t, panels: [(recipient, "watcher"), (other, "watcher")]) + [
            line(stdin(id, .doorbell, "submitted", route: "typed", panel: recipient, name: "watcher"), t.addingTimeInterval(1)),
            line(stdin(id, .doorbellSkipped, "draft", panel: other, name: "watcher"), t.addingTimeInterval(1)),
            MailboxClaimLog.line(id: id, recipientPanel: recipient, byPanel: recipient, via: "recv", at: t.addingTimeInterval(3)),
        ])
        try deliverFile(id, to: recipient, read: true)
        try deliverFile(id, to: other, read: false)
        let rows = try status(id).recipients
        XCTAssertEqual(rows.count, 2)
        let first = try XCTUnwrap(rows.first { $0.panelId == recipient })
        let second = try XCTUnwrap(rows.first { $0.panelId == other })
        XCTAssertEqual(first.delivery, .delivered)
        XCTAssertEqual(first.read, .read)
        XCTAssertEqual(second.delivery, .held)
        XCTAssertEqual(second.read, .unread)
    }

    func testTopicOnlyEnvelopeIsSentToNoRecipients() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog([
            line(.received(id: id, from: "owner", to: nil, topic: "ci.status"), t),
            line(.resolved(id: id, recipients: []), t),
            line(.cleaned(id: id), t),
        ])
        let report = try status(id)
        XCTAssertEqual(report.state, .sent)
        XCTAssertTrue(report.recipients.isEmpty)
        XCTAssertEqual(report.topic, "ci.status")
    }

    func testRejectedEnvelopeShowsItsReason() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog([
            line(.received(id: id, from: "owner", to: "nobody", topic: nil), t),
            line(.resolved(id: id, recipients: []), t),
            line(.rejected(id: id, reason: "no live panel named 'nobody'"), t),
        ])
        let report = try status(id)
        XCTAssertEqual(report.state, .rejected)
        XCTAssertEqual(report.rejectedReason, "no live panel named 'nobody'")
    }

    /// C11H-359: from, to, topic, a recipient's name and a reason can come from
    /// another machine. `mailbox status` prints each control as `\xHH` and keeps
    /// one line per field.
    func testStatusPrintsLinkedControlsAsText() {
        let controls = "\u{1B}]2;x\u{07}\u{1B}]9;y\u{07}\u{9B}31m\u{7F}\r\nz"
        let escaped = "\\x1B]2;x\\x07\\x1B]9;y\\x07\\x9B31m\\x7F\\x0D\\x0Az"
        let now = Date(timeIntervalSince1970: 1_793_000_600)
        let zone = TimeZone(identifier: "UTC")!
        func text(_ value: String, _ state: MailboxReceiptStatus.State) -> String {
            let lead = MailboxReceiptStatus.Recipient(name: "lead" + value, panelId: recipient, sentAt: now,
                                                      delivery: .notRung, deliveryReason: "busy" + value)
            return MailboxReceiptStatus.Report(
                id: newId(now), workspaceId: workspace, state: state, from: "lyra" + value, to: "lead" + value,
                topic: "plan" + value, acceptedAt: now, rejectedReason: "no panel" + value,
                recipients: state == .sent ? [lead] : [], scannedBytes: 0, scanTruncated: false
            ).humanText(now: now, timeZone: zone)
        }
        for state in [MailboxReceiptStatus.State.sent, .rejected] {
            let hostile = text(controls, state), plain = text(" plain", state)
            let scalars = hostile.unicodeScalars.map(\.value)
            XCTAssertFalse(scalars.contains { ($0 < 0x20 && $0 != 0x0A) || (0x7F...0x9F).contains($0) }, hostile)
            XCTAssertTrue(hostile.contains("from lyra\(escaped)  to lead\(escaped)  topic plan\(escaped)"), hostile)
            XCTAssertTrue(hostile.contains(state == .sent ? "lead\(escaped) (" : "rejected: no panel\(escaped)"), hostile)
            XCTAssertEqual(hostile.unicodeScalars.filter { $0 == "\n" }.count,
                           plain.unicodeScalars.filter { $0 == "\n" }.count, hostile)
        }
        XCTAssertTrue(text(" plain", .sent).contains("delivered  no, the doorbell does not ring this panel (busy plain)"))
    }

    // MARK: - Scenario 1: unknown ids are clean errors

    func testUnknownAndMalformedIdsAreCleanErrors() throws {
        try writeLog(dispatched(newId(Date().addingTimeInterval(-30)), at: Date().addingTimeInterval(-30)))
        let missing = newId(Date().addingTimeInterval(-10))
        XCTAssertThrowsError(try status(missing)) {
            XCTAssertEqual($0 as? MailboxReceiptStatus.Failure, .notFound(missing))
        }
        XCTAssertThrowsError(try status("not-a-ulid")) {
            XCTAssertEqual($0 as? MailboxReceiptStatus.Failure, .invalidId("not-a-ulid"))
        }
    }

    func testEnvelopeStillInOutboxIsQueued() throws {
        let id = newId(Date().addingTimeInterval(-10))
        let outbox = mailboxes(workspace).appendingPathComponent(MailboxLayout.outboxDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: outbox.appendingPathComponent(MailboxLayout.envelopeFilename(id: id)))
        XCTAssertEqual(try status(id).state, .queued)
    }

    func testCrossWorkspaceSendIsFoundInTheRecipientsLog() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        // The sender's workspace logged other traffic; the recipient's dispatched it.
        try writeLog(dispatched(newId(t), at: t))
        let elsewhere = UUID()
        try FileManager.default.createDirectory(at: mailboxes(elsewhere), withIntermediateDirectories: true)
        try dispatched(id, at: t).joined()
            .write(to: mailboxes(elsewhere).appendingPathComponent(MailboxLayout.dispatchLogFileName), atomically: true, encoding: .utf8)
        XCTAssertEqual(try status(id).workspaceId, elsewhere)
    }

    // MARK: - Scenario 5: bounded on 5,000 envelopes

    func testFiveThousandEnvelopeQueryIsBounded() throws {
        let count = 5_000
        let start = Date().addingTimeInterval(-Double(count) - 60)
        // One envelope's rows are serialized once and every envelope gets a
        // copy with its own id and times, and only the two queried ids get an
        // inbox file (the query opens no other): six serializations and two
        // files of setup, not 30,000 and 5,000.
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        stamp.timeZone = TimeZone(identifier: "UTC")
        let templateId = newId(start)
        let templateRows = dispatched(templateId, at: start) + [
            line(stdin(templateId, .buffered, nil), start),
            line(stdin(templateId, .doorbell, "submitted", route: "typed"), start.addingTimeInterval(0.5)),
            line(.cleaned(id: templateId), start),
        ]
        let sentStamp = stamp.string(from: start), ringStamp = stamp.string(from: start.addingTimeInterval(0.5))
        XCTAssertEqual(templateRows.filter { $0.contains("\"\(sentStamp)\"") }.count, templateRows.count - 1,
                       "the stamp writes the log's own ts format")
        XCTAssertEqual(templateRows.filter { $0.contains("\"\(ringStamp)\"") }.count, 1)
        var lines: [String] = []
        var ids: [String] = []
        lines.reserveCapacity(count * templateRows.count)
        for index in 0..<count {
            let t = start.addingTimeInterval(Double(index))
            let id = newId(t)
            ids.append(id)
            let sent = stamp.string(from: t), ring = stamp.string(from: t.addingTimeInterval(0.5))
            for row in templateRows {
                lines.append(row.replacingOccurrences(of: templateId, with: id)
                    .replacingOccurrences(of: ringStamp, with: ring)
                    .replacingOccurrences(of: sentStamp, with: sent))
            }
        }
        try writeLog(lines)
        try deliverFile(ids[0], to: recipient, read: false)
        try deliverFile(ids[count - 1], to: recipient, read: false)
        // Many quiet workspaces: their logs predate the send and are skipped by mtime.
        for _ in 0..<200 {
            let quiet = mailboxes(UUID())
            try FileManager.default.createDirectory(at: quiet, withIntermediateDirectories: true)
            let log = quiet.appendingPathComponent(MailboxLayout.dispatchLogFileName)
            try lines.prefix(50).joined().write(to: log, atomically: true, encoding: .utf8)
            var times = [timeval(tv_sec: Int(start.timeIntervalSince1970) - 3600, tv_usec: 0),
                         timeval(tv_sec: Int(start.timeIntervalSince1970) - 3600, tv_usec: 0)]
            XCTAssertEqual(utimes(log.path, &times), 0)
        }
        let logBytes = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: logURL.path)[.size] as? Int)

        let newest = try status(ids[count - 1])
        let oldest = try status(ids[0])

        XCTAssertEqual(newest.recipients.first?.delivery, .delivered)
        XCTAssertEqual(oldest.recipients.first?.delivery, .delivered)
        // The binary search skips almost the whole log for a recent message.
        XCTAssertLessThan(newest.scannedBytes, logBytes / 20, "newest scanned \(newest.scannedBytes) of \(logBytes)")
        XCTAssertLessThanOrEqual(oldest.scannedBytes, logBytes + 64 * 1024)
        // Bytes, not wall time: a loaded build host must not flake this.
        print("C11-550 bound: log \(logBytes) B, newest \(newest.scannedBytes) B, oldest \(oldest.scannedBytes) B")
    }

    func testScanStopsAtItsByteBudget() throws {
        let t = Date().addingTimeInterval(-600)
        let id = newId(t)
        var lines = dispatched(id, at: t)
        let filler = newId(t)
        for index in 0..<2_000 {
            lines.append(line(stdin(filler, .buffered, nil), t.addingTimeInterval(Double(index) * 0.1)))
        }
        lines.append(line(stdin(id, .doorbell, "submitted", route: "typed"), t.addingTimeInterval(300)))
        try writeLog(lines)
        var limits = MailboxReceiptStatus.Limits()
        limits.maxScanBytes = 64 * 1024
        limits.chunkBytes = 16 * 1024
        let report = try MailboxReceiptStatus.status(id: id, workspacesRoot: workspacesRoot, limits: limits)
        XCTAssertTrue(report.scanTruncated)
        XCTAssertLessThanOrEqual(report.scannedBytes, 64 * 1024 + 16 * 1024)
    }

    /// A panel that moved keeps its inbox and `copied` row in the old
    /// workspace; its doorbell rows are written by the new one.
    func testMovedPanelMergesRowsFromBothWorkspaces() throws {
        let t = Date().addingTimeInterval(-900)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [line(stdin(id, .buffered, nil), t)])
        let moved = UUID()
        try FileManager.default.createDirectory(at: mailboxes(moved), withIntermediateDirectories: true)
        try line(stdin(id, .doorbell, "submitted", route: "typed"), t.addingTimeInterval(600))
            .write(to: mailboxes(moved).appendingPathComponent(MailboxLayout.dispatchLogFileName), atomically: true, encoding: .utf8)
        try deliverFile(id, to: recipient, read: false)
        let report = try status(id)
        XCTAssertEqual(report.workspaceId, workspace)
        XCTAssertEqual(report.from, "owner")
        let row = try XCTUnwrap(report.recipients.first)
        XCTAssertEqual(row.delivery, .delivered)
        XCTAssertEqual(row.read, .unread)
    }

    func testOpenCodeReplayAlreadyAdmittedIsDelivered() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbell, "started", route: "opencode_plugin"), t.addingTimeInterval(1)),
            line(stdin(id, .doorbell, "native_already_admitted", route: "opencode_plugin"), t.addingTimeInterval(3)),
        ])
        try deliverFile(id, to: recipient, read: false)
        XCTAssertEqual(try status(id).recipients.first?.delivery, .delivered)
    }

    func testRetriedSkipsAreHeldOrPendingNotNeverRung() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [line(stdin(id, .doorbellSkipped, "unavailable"), t.addingTimeInterval(1))])
        try deliverFile(id, to: recipient, read: false)
        var row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .held)
        XCTAssertEqual(row.deliveryReason, "unknown_prompt")

        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbellSkipped, "flagged"), t.addingTimeInterval(1)),
            line(stdin(id, .doorbellSkipped, "gate_closed"), t.addingTimeInterval(2)),
        ])
        row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .pending)
    }

    /// C11-580: a panel with no agent process has no idle edge coming. The
    /// sender reads "cannot ring", and the queue row that always follows the
    /// skip does not turn it back into a wait.
    func testNoAgentConnectionReadsCannotRingNotPending() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbellSkipped, "agent_not_foreground"), t.addingTimeInterval(1)),
            line(stdin(id, .buffered, nil), t.addingTimeInterval(1)),
        ])
        try deliverFile(id, to: recipient, read: false)
        let row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .notRung)
        XCTAssertEqual(row.deliveryReason, "agent_not_foreground")
    }

    /// C11-742: a skip that says the doorbell does not ring the panel keeps saying it after the arrival's queue row, so
    /// mail held at an idle prompt never reads "waiting for the agent's next idle prompt". `mailbox.doorbell=off` on
    /// a panel that set its own delivery says so in plain words, here and in `fleet`. A rescan that queues the mail
    /// again for a new agent starts over, and a `flagged` row from an older c11 reads as the wait it was.
    func testANotRungHoldKeepsItsNameAfterTheQueueRow() throws {
        let now = Date()
        let t = now.addingTimeInterval(-90)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbellSkipped, "opted_out"), t.addingTimeInterval(1)),
            line(stdin(id, .buffered, nil), t.addingTimeInterval(1)),
        ])
        try deliverFile(id, to: recipient, read: false)
        var report = try status(id)
        var row = try XCTUnwrap(report.recipients.first)
        XCTAssertEqual(row.delivery, .notRung)
        XCTAssertEqual(row.deliveryReason, "opted_out")
        var text = report.humanText(now: now)
        XCTAssertFalse(text.contains("idle prompt"), text)
        XCTAssertTrue(text.contains("delivered  no, the panel set mailbox.doorbell=off, so c11 does not ring it"), text)
        let field = try XCTUnwrap(FleetSnapshot.unreadField(count: 1, oldestAt: t, now: now,
            formatter: ISO8601DateFormatter(), waitCode: "opted_out") as? [String: Any])
        XCTAssertEqual(field["reason_text"] as? String, "the panel set mailbox.doorbell=off, so c11 does not ring it")

        // The agent exited to its shell, and the next one is queued again by a rescan whose look logs its own hold.
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .buffered, nil), t.addingTimeInterval(1)),
            line(stdin(id, .doorbellSkipped, "shell_prompt"), t.addingTimeInterval(20)),
            line(stdin(id, .buffered, "inbox_rescan"), t.addingTimeInterval(40)),
        ])
        row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .pending, "the rescan queued it for the new agent")
        XCTAssertEqual(row.waitReason, "waiting_for_idle")

        let legacy = newId(t)
        try writeLog(dispatched(legacy, at: t) + [
            line(stdin(legacy, .doorbellSkipped, "flagged"), t.addingTimeInterval(1)),
            line(stdin(legacy, .buffered, nil), t.addingTimeInterval(1)),
        ])
        try deliverFile(legacy, to: recipient, read: false)
        report = try status(legacy)
        row = try XCTUnwrap(report.recipients.first)
        XCTAssertEqual(row.delivery, .pending)
        XCTAssertEqual(row.waitReason, "flagged")
        text = report.humanText(now: now)
        XCTAssertTrue(text.contains("pending 1m: held: flagged"), text)
    }

    /// C11H-184: hc reports an agent c11 has not confirmed yet (a relaunch, a
    /// reconnecting link). The mail waits; the sender is not told to go around.
    func testUnconfirmedAgentReadsPendingNotCannotRing() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbellSkipped, "agent_unconfirmed"), t.addingTimeInterval(1)),
            line(stdin(id, .buffered, nil), t.addingTimeInterval(1)),
        ])
        try deliverFile(id, to: recipient, read: false)
        let row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .pending)
    }

    /// C11-580: once the panel's agent connects, the queued mail rings and the
    /// earlier "cannot ring" gives way to the delivery.
    func testRingAfterNoAgentConnectionReadsDelivered() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbellSkipped, "agent_not_foreground"), t.addingTimeInterval(1)),
            line(stdin(id, .buffered, nil), t.addingTimeInterval(1)),
            line(stdin(id, .doorbell, "submitted"), t.addingTimeInterval(20)),
        ])
        try deliverFile(id, to: recipient, read: false)
        let row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .delivered)
    }

    /// C11-555: a turn-less panel's re-ring wait is pending, not a composer hold.
    func testTurnlessRecheckIsPendingNotHeld() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbellSkipped, "once_per_idle"), t.addingTimeInterval(1)),
            line(.doorbellRecheck(id: id, recipient: "lead", reason: "turnless_idle", nextMs: 200_000,
                                  recipientPanel: recipient), t.addingTimeInterval(1)),
        ])
        try deliverFile(id, to: recipient, read: false)
        let row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .pending)
        XCTAssertEqual(row.deliveryReason, "turnless_idle")
    }

    /// C11-557: an OpenCode 2 snapshot waiting for its native replay is
    /// pending, not a composer hold.
    func testNativeHoldRecheckIsPendingNotHeld() throws {
        let t = Date().addingTimeInterval(-30)
        let id = newId(t)
        try writeLog(dispatched(id, at: t) + [
            line(stdin(id, .doorbellSkipped, "native_attempt_unconfirmed"), t.addingTimeInterval(1)),
            line(.doorbellRecheck(id: id, recipient: "lead", reason: "native_hold", nextMs: 58_000,
                                  recipientPanel: recipient), t.addingTimeInterval(1)),
        ])
        try deliverFile(id, to: recipient, read: false)
        let row = try XCTUnwrap(try status(id).recipients.first)
        XCTAssertEqual(row.delivery, .pending)
        XCTAssertEqual(row.deliveryReason, "native_hold")
    }

    /// An id whose rows lie past the byte budget is a scan-limit error, never
    /// "not found".
    func testBudgetExhaustedBeforeTheIdIsAScanLimitError() throws {
        let t = Date().addingTimeInterval(-900)
        let id = newId(t)
        var lines: [String] = []
        let filler = newId(t)
        for index in 0..<2_000 {
            lines.append(line(stdin(filler, .buffered, nil), t.addingTimeInterval(Double(index) * 0.1)))
        }
        lines += dispatched(id, at: t.addingTimeInterval(400))
        try writeLog(lines)
        var limits = MailboxReceiptStatus.Limits()
        limits.maxScanBytes = 64 * 1024
        limits.chunkBytes = 16 * 1024
        XCTAssertThrowsError(try MailboxReceiptStatus.status(id: id, workspacesRoot: workspacesRoot, limits: limits)) {
            XCTAssertEqual($0 as? MailboxReceiptStatus.Failure, .scanLimit(id))
        }
    }

    // MARK: - Writers

    /// The dispatcher and a drain both append to `_dispatch.log`. Neither may
    /// overwrite the other's line.
    func testDispatchLogAppendsKeepADrainsClaimRow() throws {
        let log = MailboxDispatchLog(url: logURL)
        log.append(.received(id: "A", from: "owner", to: "lead", topic: nil))
        log.flush()
        MailboxClaimLog.append(ids: ["B"], recipientPanel: recipient, byPanel: recipient, via: "recv",
                               mailboxesRoot: mailboxes(workspace))
        log.append(.cleaned(id: "A"))
        log.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        let events = text.split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
        XCTAssertEqual(events.compactMap { $0["event"] as? String }, ["received", "claimed", "cleaned"], text)
        let claim = try XCTUnwrap(events.first { $0["event"] as? String == "claimed" })
        XCTAssertEqual(claim["by_panel"] as? String, recipient.uuidString.lowercased())
        XCTAssertEqual(claim["recipient_panel"] as? String, recipient.uuidString.lowercased())
    }

    /// Two writers at once (the dispatcher's queue and drains on other
    /// threads): every row lands whole and none is lost.
    func testConcurrentWritersProduceNoTornRows() throws {
        let log = MailboxDispatchLog(url: logURL)
        let rounds = 400
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) {
            for index in 0..<rounds {
                log.append(.handler(id: "D\(index)", recipient: "lead", handler: "stdin", outcome: .buffered,
                                    bytes: nil, elapsedMs: nil, reason: String(repeating: "x", count: 300)))
            }
            log.flush()
        }
        for worker in 0..<4 {
            DispatchQueue.global().async(group: group) {
                for index in 0..<(rounds / 4) {
                    MailboxClaimLog.append(ids: ["C\(worker)-\(index)"], recipientPanel: self.recipient,
                                           byPanel: self.recipient, via: "recv", mailboxesRoot: self.mailboxes(self.workspace))
                }
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 30), .success)
        log.flush()
        let lines = try String(contentsOf: logURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, rounds * 2)
        let parsed = lines.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
        XCTAssertEqual(parsed.count, lines.count, "a torn or interleaved row did not parse")
        XCTAssertEqual(parsed.filter { $0["event"] as? String == "claimed" }.count, rounds)
        XCTAssertEqual(parsed.filter { $0["event"] as? String == "handler" }.count, rounds)
    }

    /// The claimed row is best effort: an unwritable log neither throws nor
    /// creates anything, so a drain's claim and print are unaffected.
    func testClaimRowWriteFailureIsSilent() {
        let missing = root.appendingPathComponent("no-such-workspace/mailboxes", isDirectory: true)
        MailboxClaimLog.append(ids: [newId(Date())], recipientPanel: recipient, byPanel: recipient,
                               via: "recv", mailboxesRoot: missing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testCopiedAndHandlerRowsNameTheRecipientPanel() throws {
        let copied = MailboxDispatchLog.serialize(event: .copied(id: "A", recipient: "lead", recipientPanel: recipient), at: Date())
        XCTAssertTrue(copied.contains("\"recipient_panel\":\"\(recipient.uuidString.lowercased())\""), copied)
        let handler = MailboxDispatchLog.serialize(event: stdin("A", .doorbell, "submitted"), at: Date())
        XCTAssertTrue(handler.contains("\"recipient_panel\":\"\(recipient.uuidString.lowercased())\""), handler)
    }

    func testClaimerComesFromThePanelEnvironment() {
        XCTAssertEqual(MailboxClaimLog.callerPanelId(["C11_PANEL_ID": recipient.uuidString]), recipient)
        XCTAssertEqual(MailboxClaimLog.callerPanelId(["CMUX_SURFACE_ID": other.uuidString]), other)
        XCTAssertEqual(MailboxClaimLog.callerPanelId(["C11_TAB_ID": other.uuidString]), other)
        XCTAssertEqual(MailboxClaimLog.callerPanelId(["C11_SURFACE_ID": other.uuidString]), other)
        XCTAssertEqual(MailboxClaimLog.callerPanelId(["CMUX_TAB_ID": other.uuidString]), other)
        XCTAssertNil(MailboxClaimLog.callerPanelId([:]))
    }

    func testULIDTimeRoundTrips() throws {
        let at = Date(timeIntervalSince1970: 1_793_000_000.123)
        let decoded = try XCTUnwrap(MailboxReceiptStatus.ulidTime(MailboxULID.make(now: at)))
        XCTAssertEqual(decoded.timeIntervalSince1970, 1_793_000_000.123, accuracy: 0.001)
        XCTAssertNil(MailboxReceiptStatus.ulidTime("ZZZZZZZZZZZZZZZZZZZZZZZZZZ"))
    }

    // MARK: - Scenario 4: fleet field

    func testFleetUnreadFieldCarriesCountAgeAndReasonOnly() throws {
        let formatter = ISO8601DateFormatter()
        let now = Date(timeIntervalSince1970: 1_793_000_600)
        let oldest = now.addingTimeInterval(-1_020)
        let field = try XCTUnwrap(FleetSnapshot.unreadField(count: 3, oldestAt: oldest, now: now, formatter: formatter) as? [String: Any])
        XCTAssertEqual(Set(field.keys), ["count", "oldest_at", "oldest_age_seconds",
                                         "reason", "reason_since", "reason_text"], "no body field")
        XCTAssertTrue(field["reason"] is NSNull, "no hold seen: no reason")
        XCTAssertEqual(field["count"] as? Int, 3)
        XCTAssertEqual(field["oldest_age_seconds"] as? Int, 1_020)
        XCTAssertEqual(field["oldest_at"] as? String, formatter.string(from: oldest))

        let empty = try XCTUnwrap(FleetSnapshot.unreadField(count: 0, oldestAt: oldest, now: now, formatter: formatter) as? [String: Any])
        XCTAssertTrue(empty["oldest_age_seconds"] is NSNull)
        XCTAssertTrue(FleetSnapshot.unreadField(count: nil, oldestAt: nil, now: now, formatter: formatter) is NSNull)
    }
}

// MARK: - C11H-445: status names whether delivery was set or defaulted

extension MailboxReceiptStatusTests {
    private func copiedWith(_ id: String, delivery: String, source: String, at: Date) -> [String] {
        [
            line(.received(id: id, from: "owner", to: "lead", topic: "plan"), at),
            line(.resolved(id: id, recipients: ["lead"]), at),
            line(.copied(id: id, recipient: "lead", recipientPanel: recipient, delivery: delivery,
                         deliverySource: source), at),
        ]
    }

    func testStatusSaysDeliveryIsOnByDefaultOrSetByThePanel() throws {
        let zone = TimeZone(identifier: "America/Los_Angeles")!
        let now = Date()
        let cases: [(String, String, String)] = [
            ("stdin", "default", "push       stdin, on by default"),
            ("silent", "explicit", "push       silent, set by the panel"),
            ("off", "explicit", "push       off, set by the panel"),
            ("off", "doorbell_off", "push       off, the panel set mailbox.doorbell=off"),
            ("off", "none", "push       off, no agent with a doorbell in this panel"),
        ]
        for (offset, (value, source, expected)) in cases.enumerated() {
            let sent = now.addingTimeInterval(-Double(60 + offset))
            let id = newId(sent)
            try writeLog(copiedWith(id, delivery: value, source: source, at: sent))
            try deliverFile(id, to: recipient, read: false)
            let report = try status(id)
            XCTAssertTrue(report.humanText(now: now, timeZone: zone).contains(expected), expected)
            let json = try XCTUnwrap((report.jsonObject(timeZone: zone, now: now)["recipients"] as? [[String: Any]])?.first)
            let setting = try XCTUnwrap(json["delivery_setting"] as? [String: String])
            XCTAssertEqual(setting, ["value": value, "source": source])
        }
    }

    func testARowFromBeforeTheSettingPrintsNoPushLine() throws {
        let now = Date()
        let id = newId(now.addingTimeInterval(-30))
        try writeLog(dispatched(id, at: now.addingTimeInterval(-30)))
        try deliverFile(id, to: recipient, read: false)
        let report = try status(id)
        XCTAssertFalse(report.humanText(now: now).contains("push "))
        let json = try XCTUnwrap((report.jsonObject(now: now)["recipients"] as? [[String: Any]])?.first)
        XCTAssertTrue(json["delivery_setting"] is NSNull)
    }
}
