import XCTest
import Darwin

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

/// Ring decision for C11-394. No PTY and no Workspace: every guard is an
/// input on `MailboxDoorbell.decide`.
final class MailboxDoorbellTests: XCTestCase {

    private func entry(
        id: String,
        block: String = "<c11-msg/>"
    ) -> MailboxStdinBuffer.Entry {
        MailboxStdinBuffer.Entry(
            id: id,
            recipientName: "watcher",
            block: block,
            bufferedAt: Date(timeIntervalSince1970: 1_000)
        )
    }

    private func openGate() -> MailboxStdinDelivery.Gate {
        MailboxStdinDelivery.Gate(isAgentKind: true, ownsTerminal: true)
    }

    private func gateAt(_ seconds: TimeInterval, journalTurnOpen: Bool = false) -> MailboxStdinDelivery.Gate {
        MailboxStdinDelivery.Gate(isAgentKind: true, ownsTerminal: true, journalTurnOpen: journalTurnOpen,
                                  now: Date(timeIntervalSince1970: seconds))
    }

    /// The screen shows an empty composer whenever the ring asks for it.
    private func emptyScreen(_ captures: Box<[Bool]>,
                             idle: MailboxIdleScreen.Verdict = .idle) -> (Bool) -> MailboxDoorbell.Input {
        { capture in
            captures.value.append(capture)
            var input = MailboxDoorbell.Input()
            input.prompt = capture ? .empty : nil
            input.idleScreen = capture ? idle : nil
            return input
        }
    }

    private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    private func openPrompt(_ state: MailboxStdinBufferStore, _ surface: UUID) {
        state.buffer.noteAgentTurn(
            surfaceId: surface,
            atPrompt: true,
            at: Date(timeIntervalSince1970: 10)
        )
    }

    private func admit(
        state: MailboxStdinBufferStore,
        surfaceId: UUID,
        id: String = "env-1",
        gate: MailboxStdinDelivery.Gate? = nil,
        ring: ((Bool) -> MailboxDoorbell.Input)? = nil,
        note: ((MailboxDoorbell.Decision, MailboxDoorbell.Arrival) -> Void)? = nil
    ) -> MailboxStdinDelivery.AdmitResult {
        MailboxStdinDelivery.deliver(
            state: state,
            surfaceId: surfaceId,
            entry: entry(id: id),
            gate: gate ?? openGate(),
            logEvicted: { _ in },
            ringInput: ring,
            noteRing: note
        )
    }

    // MARK: - Prompt

    func testEmptyAndSuggestionRing() {
        XCTAssertEqual(MailboxDoorbell.decide(MailboxDoorbell.Input()), .ring)
        var suggestion = MailboxDoorbell.Input()
        suggestion.prompt = .suggestion
        XCTAssertEqual(MailboxDoorbell.decide(suggestion), .ring)
        XCTAssertTrue(FeedAnswerPromptCommit.admits(.empty))
        XCTAssertTrue(FeedAnswerPromptCommit.admits(.suggestion))
    }

    func testDraftDialogUnknownAndUnavailableDoNotRing() {
        let refused: [(PromptInputState, String)] = [
            (.draft, "draft"),
            (.dialog, "dialog"),
            (.unknown, "unknown_prompt"),
            (.unavailable, "unavailable"),
        ]
        for (state, reason) in refused {
            XCTAssertFalse(FeedAnswerPromptCommit.admits(state))
            XCTAssertEqual(FeedAnswerPromptCommit.refusalReason(state), reason)
            var input = MailboxDoorbell.Input()
            input.prompt = state
            XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: reason))
            XCTAssertEqual(MailboxDoorbell.arrival(for: .skip(reason: reason)), .keep(reason: reason))
        }
        var missing = MailboxDoorbell.Input()
        missing.prompt = nil
        XCTAssertEqual(MailboxDoorbell.decide(missing), .skip(reason: "unavailable"))
    }

    func testInvitationIsTheFixedSentenceWithoutANewline() {
        XCTAssertEqual(
            MailboxDoorbell.text,
            "c11 mail waiting: run c11 mailbox recv --ack"
        )
        XCTAssertNil(FeedAnswerTextPolicy.refusalCode(for: MailboxDoorbell.text))
    }

    // MARK: - Operator quiet window

    func testFocusedRecentKeyDefersAndUnfocusedRings() {
        var typing = MailboxDoorbell.Input()
        typing.focused = true
        typing.operatorKeyAge = 0
        XCTAssertEqual(MailboxDoorbell.decide(typing), .deferRing(after: 3))

        var almost = MailboxDoorbell.Input()
        almost.focused = true
        almost.operatorKeyAge = 1
        XCTAssertEqual(MailboxDoorbell.decide(almost), .deferRing(after: 2))

        var quiet = MailboxDoorbell.Input()
        quiet.focused = true
        quiet.operatorKeyAge = 3
        XCTAssertEqual(MailboxDoorbell.decide(quiet), .ring)

        var elsewhere = MailboxDoorbell.Input()
        elsewhere.focused = false
        elsewhere.operatorKeyAge = 0
        XCTAssertEqual(MailboxDoorbell.decide(elsewhere), .ring)
    }

    // MARK: - Once per idle and rate cap

    func testSecondMailInTheSameEpochDrops() {
        var again = MailboxDoorbell.Input()
        again.rungThisEpoch = true
        XCTAssertEqual(MailboxDoorbell.decide(again), .skip(reason: "once_per_idle"))
        XCTAssertEqual(
            MailboxDoorbell.arrival(for: .skip(reason: "once_per_idle")),
            .keep(reason: "once_per_idle")
        )

        var next = MailboxDoorbell.Input()
        next.rungThisEpoch = false
        next.epoch = "2|idle|completed"
        XCTAssertEqual(MailboxDoorbell.decide(next), .ring)
    }

    func testRecentInterruptionDefersDoorbellUntilNextLook() {
        var transitioning = MailboxDoorbell.Input(prompt: .empty)
        transitioning.journalInterruptionSettling = true
        XCTAssertEqual(
            MailboxDoorbell.decide(transitioning),
            .deferRing(after: MailboxDoorbellSequence.shortRecheck)
        )
        transitioning.journalInterruptionSettling = false
        XCTAssertEqual(MailboxDoorbell.decide(transitioning), .ring)
    }

    func testAttemptAtTheCapIsCapped() {
        XCTAssertEqual(MailboxDoorbell.rateCap, 20)
        var capped = MailboxDoorbell.Input()
        capped.recentAttempts = MailboxDoorbell.rateCap
        XCTAssertEqual(MailboxDoorbell.decide(capped), .skip(reason: "rate_capped"))
        XCTAssertEqual(
            MailboxDoorbell.arrival(for: .skip(reason: "rate_capped")),
            .keep(reason: "rate_capped")
        )

        var allowed = MailboxDoorbell.Input()
        allowed.recentAttempts = MailboxDoorbell.rateCap - 1
        XCTAssertEqual(MailboxDoorbell.decide(allowed), .ring)
    }

    func testTextBoxInputDefersAndUnsentTextSkips() {
        let now = Date(timeIntervalSince1970: 5_000)
        let age = MailboxDoorbellSequence.operatorKeyAge(
            keyAt: nil,
            inputAt: now.addingTimeInterval(-1),
            now: now
        )
        var typing = MailboxDoorbell.Input()
        typing.focused = true
        typing.operatorKeyAge = age
        XCTAssertEqual(MailboxDoorbell.decide(typing), .deferRing(after: 2))

        XCTAssertEqual(
            MailboxDoorbellSequence.operatorKeyAge(
                keyAt: now.addingTimeInterval(-10),
                inputAt: now.addingTimeInterval(-1),
                now: now
            ),
            1
        )

        var unsent = MailboxDoorbell.Input()
        unsent.prompt = .empty
        unsent.textBoxUnsent = MailboxDoorbellSequence.textBoxHoldsUnsent("fix the todo")
        XCTAssertEqual(MailboxDoorbell.decide(unsent), .skip(reason: "draft"))
        XCTAssertFalse(MailboxDoorbellSequence.textBoxHoldsUnsent("  \n"))
    }

    func testAttemptExactlyOneWindowOldDoesNotCount() {
        let start = Date(timeIntervalSince1970: 10_000)
        var ledger = MailboxDoorbell.Ledger()
        ledger.beginAttempt(at: start, epoch: "1|idle|completed")
        ledger.beginAttempt(at: start.addingTimeInterval(1), epoch: "1|idle|completed")
        ledger.beginAttempt(at: start.addingTimeInterval(2), epoch: "1|idle|completed")
        XCTAssertEqual(ledger.rings(at: start.addingTimeInterval(599)), 3)
        XCTAssertEqual(ledger.rings(at: start.addingTimeInterval(600)), 2)
        XCTAssertEqual(ledger.rings(at: start.addingTimeInterval(602)), 0)
        ledger.endAttempt()
        XCTAssertFalse(ledger.inFlight)
        XCTAssertTrue(ledger.rung(in: "1|idle|completed"))
        XCTAssertFalse(ledger.rung(in: "2|idle|completed"))
    }

    func testInFlightKeepsTheNewArrival() {
        var flying = MailboxDoorbell.Input()
        flying.inFlight = true
        flying.rungThisEpoch = true
        XCTAssertEqual(MailboxDoorbell.decide(flying), .skip(reason: "in_flight"))
        XCTAssertEqual(
            MailboxDoorbell.arrival(for: .skip(reason: "in_flight")),
            .keep(reason: "in_flight")
        )
    }

    // MARK: - Attention and delivery

    func testSuppressedRings() {
        var suppressed = MailboxDoorbell.Input()
        suppressed.suppressed = true
        XCTAssertEqual(MailboxDoorbell.decide(suppressed), .ring)
    }

    func testOptOutAndNonStdinTypeNothing() {
        var opted = MailboxDoorbell.Input()
        opted.optedOut = true
        XCTAssertEqual(MailboxDoorbell.decide(opted), .skip(reason: "opted_out"))
        XCTAssertEqual(MailboxDoorbell.arrival(for: .skip(reason: "opted_out")), .keep(reason: "opted_out"))

        var other = MailboxDoorbell.Input()
        other.stdinDelivery = false
        XCTAssertEqual(MailboxDoorbell.decide(other), .skip(reason: "not_stdin"))
        XCTAssertEqual(MailboxDoorbell.arrival(for: .skip(reason: "not_stdin")), .keep(reason: "not_stdin"))
    }

    func testNoUnreadKeepsWithoutPushing() {
        var empty = MailboxDoorbell.Input()
        empty.hasUnread = false
        XCTAssertEqual(MailboxDoorbell.decide(empty), .skip(reason: "no_mail"))
        XCTAssertEqual(MailboxDoorbell.arrival(for: .skip(reason: "no_mail")), .keep(reason: "no_mail"))
    }

    // MARK: - Dispatch log

    func testDoorbellHandlerLineCarriesOutcomeAndReason() throws {
        let stamped = MailboxDispatchLog.serialize(
            event: .handler(
                id: "A",
                recipient: "watcher",
                handler: "stdin",
                outcome: .doorbell,
                bytes: nil,
                elapsedMs: nil,
                reason: "started"
            ),
            at: Date(timeIntervalSince1970: 0)
        )
        let obj = try JSONSerialization.jsonObject(with: Data(stamped.dropLast().utf8)) as? [String: Any]
        XCTAssertEqual(obj?["outcome"] as? String, "doorbell")
        XCTAssertEqual(obj?["reason"] as? String, "started")
        XCTAssertNil(obj?["bytes"])

        let capped = MailboxDispatchLog.serialize(
            event: .handler(
                id: "A",
                recipient: "watcher",
                handler: "stdin",
                outcome: .doorbellCapped,
                bytes: nil,
                elapsedMs: nil,
                reason: "rate_capped"
            ),
            at: Date(timeIntervalSince1970: 0)
        )
        let cappedObj = try JSONSerialization.jsonObject(with: Data(capped.dropLast().utf8)) as? [String: Any]
        XCTAssertEqual(cappedObj?["outcome"] as? String, "doorbell_capped")
        XCTAssertEqual(cappedObj?["reason"] as? String, "rate_capped")
    }

    func testHandlerOmitsNilReason() throws {
        let str = MailboxDispatchLog.serialize(
            event: .handler(
                id: "A", recipient: "w", handler: "silent", outcome: .ok,
                bytes: nil, elapsedMs: nil, reason: nil
            ),
            at: Date(timeIntervalSince1970: 0)
        )
        let obj = try JSONSerialization.jsonObject(with: Data(str.dropLast().utf8)) as? [String: Any]
        XCTAssertNil(obj?["reason"])
        XCTAssertNil(obj?["bytes"])
        XCTAssertEqual(obj?["outcome"] as? String, "ok")
    }

    // MARK: - deliver()

    /// Mid-turn: enqueue only. Do not ring and do not paste.
    func testClosedGateDoesNotRingOrPaste() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: false, at: Date(timeIntervalSince1970: 10))
        var captures: [Bool] = []
        let admitted = admit(state: state, surfaceId: surface, gate: gateAt(11), ring: { capture in
            captures.append(capture)
            return MailboxDoorbell.Input()
        })
        XCTAssertEqual(captures, [])
        guard case .buffered = admitted else {
            return XCTFail("expected a buffer, got \(admitted)")
        }
        XCTAssertEqual(state.buffer.pendingCount(surfaceId: surface), 1)
    }

    /// An open prompt rings. The block is not pasted. The envelope stays queued.
    func testAtPromptDeliveryRingsAndDoesNotPaste() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        openPrompt(state, surface)
        var read = false
        let admitted = admit(state: state, surfaceId: surface, ring: { capture in
            read = true
            var input = MailboxDoorbell.Input()
            input.prompt = capture ? .empty : nil
            return input
        })
        XCTAssertTrue(read)
        guard case .doorbell(_, let effect) = admitted else {
            return XCTFail("expected a ring, got \(admitted)")
        }
        XCTAssertEqual(effect, .ring)
        XCTAssertEqual(state.buffer.pendingCount(surfaceId: surface), 1)
    }

    func testOpenPromptRingsWithoutABlockedCapability() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        openPrompt(state, surface)
        let admitted = admit(state: state, surfaceId: surface, ring: { _ in
            MailboxDoorbell.Input()
        })
        guard case .doorbell(_, let effect) = admitted else {
            return XCTFail("expected a ring, got \(admitted)")
        }
        XCTAssertEqual(effect, .ring)
    }

    func testRateCapKeepsTheQueue() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        openPrompt(state, surface)
        state.buffer.enqueue(surfaceId: surface, entry: entry(id: "older"))
        var noted: MailboxDoorbell.Decision?
        let admitted = admit(state: state, surfaceId: surface, id: "newer", ring: { _ in
            var input = MailboxDoorbell.Input()
            input.recentAttempts = MailboxDoorbell.rateCap
            input.prompt = .empty
            return input
        }, note: { decision, _ in noted = decision })
        XCTAssertEqual(noted, .skip(reason: "rate_capped"))
        guard case .buffered = admitted else {
            return XCTFail("expected the mail to stay queued, got \(admitted)")
        }
        XCTAssertEqual(state.buffer.queuedEntries(surfaceId: surface).map(\.id), ["older", "newer"])
    }

    func testDeferDoesNotPushOrDrop() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        openPrompt(state, surface)
        let admitted = admit(state: state, surfaceId: surface, ring: { _ in
            var input = MailboxDoorbell.Input()
            input.focused = true
            input.operatorKeyAge = 1
            input.prompt = .empty
            return input
        })
        guard case .doorbell(_, let effect) = admitted else {
            return XCTFail("expected a deferred doorbell, got \(admitted)")
        }
        XCTAssertEqual(effect, .deferRing(2))
        XCTAssertEqual(state.buffer.pendingCount(surfaceId: surface), 1)
    }

    func testClosedGateDoesNotCaptureThePrompt() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        state.buffer.noteSubmit(surfaceId: surface, at: Date(timeIntervalSince1970: 10))
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: false, at: Date(timeIntervalSince1970: 10))
        var captures: [Bool] = []
        let admitted = admit(state: state, surfaceId: surface, gate: gateAt(11, journalTurnOpen: true), ring: { capture in
            captures.append(capture)
            return MailboxDoorbell.Input()
        })
        XCTAssertEqual(captures, [])
        guard case .buffered = admitted else {
            return XCTFail("expected a buffer, got \(admitted)")
        }
        XCTAssertEqual(state.buffer.pendingCount(surfaceId: surface), 1)
    }

    // MARK: - C11-398: restored sessions

    /// The observed trace: c11 restarted, the session resumed idle at its
    /// prompt, and no turn edge followed. Mail that arrives is rung through
    /// the screen read, not buffered until someone types.
    func testRestoredPanelWithNoEdgeIsRungWhenMailArrives() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        // The attach forgets the earlier process's working edge and the Return
        // that launched `claude --resume`.
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: false, at: Date(timeIntervalSince1970: 5))
        state.buffer.noteSubmit(surfaceId: surface, at: Date(timeIntervalSince1970: 9))
        state.buffer.noteAgentProcess(surfaceId: surface, process: .init(pid: 4242, startTime: 7))
        state.buffer.noteAgentAttached(surfaceId: surface, at: Date(timeIntervalSince1970: 10))
        let captures = Box<[Bool]>([])
        var held: [Date] = []
        let admitted = MailboxStdinDelivery.deliver(
            state: state, surfaceId: surface, entry: entry(id: "after-restart"), gate: gateAt(11),
            logEvicted: { _ in }, ringInput: emptyScreen(captures),
            noteHeldUntil: { held.append($0) }
        )
        XCTAssertEqual(captures.value, [false, true], "the ring reads the screen")
        guard case .doorbell(_, let effect) = admitted else {
            return XCTFail("expected a ring, got \(admitted)")
        }
        XCTAssertEqual(effect, .ring)
        XCTAssertEqual(held, [])
        XCTAssertEqual(state.buffer.pendingCount(surfaceId: surface), 1)

        // Unknown is not a pass: the same screen read refuses a draft.
        let drafted = MailboxStdinDelivery.deliver(
            state: state, surfaceId: surface, entry: entry(id: "behind-draft"), gate: gateAt(12),
            logEvicted: { _ in }, ringInput: { capture in
                var input = MailboxDoorbell.Input()
                input.prompt = capture ? .draft : nil
                return input
            }
        )
        guard case .buffered = drafted else { return XCTFail("expected a draft to hold, got \(drafted)") }
    }

    /// A real long turn: the journal is live and working, and the tool call
    /// has printed nothing for an hour. The gate stays closed, the screen is
    /// not read, and nothing waits on a decay deadline: the turn end rings.
    func testLongJournalTurnIsNeverRung() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: false, at: Date(timeIntervalSince1970: 10))
        let captures = Box<[Bool]>([])
        var held: [Date] = []
        let admitted = MailboxStdinDelivery.deliver(
            state: state, surfaceId: surface, entry: entry(id: "mid-turn"),
            gate: gateAt(10 + 3_600, journalTurnOpen: true),
            logEvicted: { _ in }, ringInput: emptyScreen(captures),
            noteHeldUntil: { held.append($0) }
        )
        XCTAssertEqual(captures.value, [])
        XCTAssertEqual(held, [])
        guard case .buffered = admitted else { return XCTFail("expected a buffer, got \(admitted)") }
        XCTAssertEqual(state.buffer.pendingCount(surfaceId: surface), 1)
    }

    /// A working edge with no journal turn behind it holds the mail until the
    /// decay deadline and reports that deadline for the recheck. Past it the
    /// turn is unknown, and (C11-712) an empty composer is not enough: a
    /// working Claude Code or Codex shows one. Only a screen read as idle rings.
    func testUnsupportedWorkingHoldsUntilTheDecayThenRingsOnlyAnIdleScreen() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: false, at: Date(timeIntervalSince1970: 10))
        let captures = Box<[Bool]>([])
        var held: [Date] = []
        let early = MailboxStdinDelivery.deliver(
            state: state, surfaceId: surface, entry: entry(id: "early"), gate: gateAt(70),
            logEvicted: { _ in }, ringInput: emptyScreen(captures),
            noteHeldUntil: { held.append($0) }
        )
        guard case .buffered = early else { return XCTFail("expected a buffer, got \(early)") }
        XCTAssertEqual(captures.value, [])
        XCTAssertEqual(held, [Date(timeIntervalSince1970: 10 + MailboxStdinBuffer.unsupportedWorkingDecay)])
        XCTAssertEqual(MailboxStdinDelivery.heldUntil(state: state, surfaceId: surface, gate: gateAt(70)), held.first)
        XCTAssertNil(MailboxStdinDelivery.heldUntil(state: state, surfaceId: surface,
                                                    gate: gateAt(70, journalTurnOpen: true)))

        // Two minutes on, the turn is still running and nothing reported it. The composer is empty, and the
        // rows around it show the spinner, or cannot say: the line is not typed.
        for screen in [MailboxIdleScreen.Verdict.liveTurn, .unread] {
            var noted: [MailboxDoorbell.Arrival] = []
            let working = MailboxStdinDelivery.deliver(
                state: state, surfaceId: surface, entry: entry(id: "mid-turn-\(screen.rawValue)"), gate: gateAt(130),
                logEvicted: { _ in }, ringInput: emptyScreen(captures, idle: screen),
                noteRing: { _, effect in noted.append(effect) },
                noteHeldUntil: { held.append($0) }
            )
            guard case .buffered = working else { return XCTFail("expected the mail to wait, got \(working)") }
            XCTAssertEqual(noted, [.keep(reason: MailboxIdleScreen.hold)], "\(screen)")
        }
        XCTAssertEqual(Array(captures.value.suffix(2)), [false, true], "the screen is read; it is what decides")

        // The same panel once its screen shows it idle at an empty prompt.
        let late = MailboxStdinDelivery.deliver(
            state: state, surfaceId: surface, entry: entry(id: "late"), gate: gateAt(130),
            logEvicted: { _ in }, ringInput: emptyScreen(captures),
            noteHeldUntil: { held.append($0) }
        )
        guard case .doorbell(_, let effect) = late else { return XCTFail("expected a ring, got \(late)") }
        XCTAssertEqual(effect, .ring)
        XCTAssertEqual(held.count, 1)
        XCTAssertNil(MailboxStdinDelivery.heldUntil(state: state, surfaceId: surface, gate: gateAt(130)))
    }

    func testPromptEpochFollowsTheTurnClock() {
        XCTAssertEqual(
            MailboxDoorbell.promptEpoch(since: Date(timeIntervalSince1970: 1.5), atPrompt: true),
            "1500|prompt"
        )
        XCTAssertEqual(
            MailboxDoorbell.promptEpoch(since: Date(timeIntervalSince1970: 1.5), atPrompt: false),
            "1500|turn"
        )
    }

    // MARK: - Re-arm

    func testCappedKeepRearmsAtTheWindowEndAndThenRings() {
        let now = Date(timeIntervalSince1970: 10_000)
        let oldest = now.addingTimeInterval(-100)
        let plan = MailboxDoorbellSequence.plan(
            decision: .skip(reason: "rate_capped"),
            attempts: [oldest, now.addingTimeInterval(-40), now.addingTimeInterval(-10)],
            now: now,
            busyExhausted: false,
            strandedDoorbell: false
        )
        XCTAssertEqual(plan.arrival, .keep(reason: "rate_capped"))
        XCTAssertEqual(plan.rearm, .at(oldest.addingTimeInterval(MailboxDoorbell.rateWindow)))

        var later = MailboxDoorbell.Input()
        later.prompt = .empty
        later.recentAttempts = 0
        let again = MailboxDoorbellSequence.plan(
            decision: MailboxDoorbell.decide(later),
            attempts: [],
            now: oldest.addingTimeInterval(MailboxDoorbell.rateWindow),
            busyExhausted: false,
            strandedDoorbell: false
        )
        XCTAssertEqual(again.arrival, .ring)
        XCTAssertEqual(again.rearm, .none)
    }

    func testBusyReadRetriesThenRearms() {
        XCTAssertTrue(MailboxDoorbellSequence.shouldRetryBusy(tryIndex: 0))
        XCTAssertTrue(MailboxDoorbellSequence.shouldRetryBusy(tryIndex: 1))
        XCTAssertFalse(MailboxDoorbellSequence.shouldRetryBusy(tryIndex: 2))
        XCTAssertFalse(MailboxDoorbellSequence.shouldRetryBusy(tryIndex: 3))
        let now = Date(timeIntervalSince1970: 20)
        let exhausted = MailboxDoorbellSequence.plan(
            decision: .skip(reason: "unavailable"),
            attempts: [],
            now: now,
            busyExhausted: true,
            strandedDoorbell: false
        )
        XCTAssertEqual(exhausted.arrival, .keep(reason: "unavailable"))
        XCTAssertEqual(exhausted.rearm, .after(MailboxDoorbellSequence.shortRecheck))
        let unreadSurface = MailboxDoorbellSequence.plan(
            decision: .skip(reason: "unavailable"),
            attempts: [],
            now: now,
            busyExhausted: false,
            strandedDoorbell: false
        )
        XCTAssertEqual(unreadSurface.rearm, .none)
    }

    func testRungEnvelopeDoesNotRingOnALaterIdle() {
        var later = MailboxDoorbell.Input()
        later.unreadIds = ["a"]
        later.coveredIds = MailboxDoorbellSequence.coveredIds(for: ["a"])
        later.rungThisEpoch = false
        later.epoch = "2|prompt"
        later.prompt = .empty
        let decision = MailboxDoorbell.decide(later)
        XCTAssertEqual(decision, .skip(reason: "already_covered"))
        let plan = MailboxDoorbellSequence.plan(
            decision: decision,
            attempts: [],
            now: Date(timeIntervalSince1970: 20),
            busyExhausted: false,
            strandedDoorbell: false,
            epoch: later.epoch
        )
        XCTAssertEqual(plan.arrival, .keep(reason: "already_covered"))
        XCTAssertEqual(plan.rearm, .none)

        var unreadPrompt = later
        unreadPrompt.prompt = nil
        XCTAssertEqual(MailboxDoorbell.decide(unreadPrompt), .skip(reason: "already_covered"))
        XCTAssertFalse(MailboxDoorbell.needsPrompt(unreadPrompt))
    }

    func testNewEnvelopeRingsOnceAndCoversTheOld() {
        var arrived = MailboxDoorbell.Input()
        arrived.unreadIds = ["a", "b"]
        arrived.coveredIds = MailboxDoorbellSequence.coveredIds(for: ["a"])
        arrived.rungThisEpoch = false
        arrived.epoch = "2|prompt"
        arrived.prompt = .empty
        XCTAssertEqual(MailboxDoorbell.decide(arrived), .ring)
        var beforeRead = arrived
        beforeRead.prompt = nil
        XCTAssertTrue(MailboxDoorbell.needsPrompt(beforeRead))
        let covered = MailboxDoorbellSequence.coveredIds(for: arrived.unreadIds)
        XCTAssertEqual(covered, ["a", "b"])

        var later = arrived
        later.coveredIds = covered
        later.epoch = "3|prompt"
        XCTAssertEqual(MailboxDoorbell.decide(later), .skip(reason: "already_covered"))
    }

    func testDraftSkipRechecksAndRingsOnceTheDraftIsGone() {
        let start = Date(timeIntervalSince1970: 1_000)
        var held = MailboxDoorbell.Input()
        held.unreadIds = ["env"]
        held.prompt = .draft
        held.epoch = "1|prompt"
        let skipped = MailboxDoorbell.decide(held)
        XCTAssertEqual(skipped, .skip(reason: "draft"))
        let waiting = MailboxDoorbellSequence.plan(
            decision: skipped,
            attempts: [],
            now: start,
            busyExhausted: false,
            strandedDoorbell: false,
            epoch: held.epoch
        )
        XCTAssertEqual(waiting.rearm, .after(MailboxDoorbellSequence.draftRecheckDelays[0]))

        var cleared = held
        cleared.prompt = .empty
        cleared.now = start.addingTimeInterval(5)
        let decision = MailboxDoorbell.decide(cleared)
        XCTAssertEqual(decision, .ring)
        let plan = MailboxDoorbellSequence.plan(
            decision: decision,
            attempts: [],
            now: cleared.now,
            busyExhausted: false,
            strandedDoorbell: false,
            draftWatch: waiting.draftWatch,
            epoch: cleared.epoch
        )
        XCTAssertEqual(plan.arrival, .ring)
        XCTAssertEqual(plan.rearm, .none)
        XCTAssertNil(plan.draftWatch)
    }

    func testPersistentDraftStopsRecheckingAfterTheBound() {
        let start = Date(timeIntervalSince1970: 0)
        let ids: Set<String> = ["a"]
        var watch: MailboxDoorbellSequence.DraftWatch?
        var now = start
        var scheduled: [TimeInterval] = []
        for _ in 0..<40 {
            let step = MailboxDoorbellSequence.nextDraftRecheck(
                watch: watch,
                epoch: "1|prompt",
                unreadIds: ids,
                now: now
            )
            watch = step.watch
            guard case .after(let delay) = step.rearm else {
                XCTFail("the same unread mail keeps a look")
                return
            }
            scheduled.append(delay)
            now = now.addingTimeInterval(delay)
            if now.timeIntervalSince(start) > MailboxDoorbellSequence.draftRecheckBound {
                break
            }
        }
        XCTAssertEqual(Array(scheduled.prefix(3)), MailboxDoorbellSequence.draftRecheckDelays)
        XCTAssertFalse(scheduled.dropFirst(3).contains { $0 != MailboxDoorbellSequence.draftRecheckInterval })
        XCTAssertGreaterThan(now.timeIntervalSince(start), MailboxDoorbellSequence.draftRecheckBound)
        XCTAssertEqual(watch?.exhausted, true)
        XCTAssertEqual(watch?.ids, ids)
        XCTAssertEqual(scheduled.last, MailboxDoorbellSequence.draftRecheckInterval)

        let kept = MailboxDoorbellSequence.nextDraftRecheck(
            watch: watch,
            epoch: "1|prompt",
            unreadIds: ids,
            now: now.addingTimeInterval(60)
        )
        XCTAssertEqual(kept.rearm, .after(MailboxDoorbellSequence.draftRecheckInterval))
        XCTAssertEqual(kept.watch?.exhausted, true)

        let turned = MailboxDoorbellSequence.nextDraftRecheck(
            watch: kept.watch,
            epoch: "2|prompt",
            unreadIds: ids,
            now: now
        )
        XCTAssertEqual(turned.rearm, .after(MailboxDoorbellSequence.draftRecheckDelays[0]))
        XCTAssertEqual(turned.watch?.exhausted, false)
        XCTAssertEqual(turned.watch?.startedAt, now)
    }

    func testPrePasteFailureLeavesTheIdlePeriodUnconsumed() {
        let now = Date(timeIntervalSince1970: 30)
        var ledger = MailboxDoorbell.Ledger()
        ledger.reserve()
        let refused = MailboxDoorbellSequence.start(
            hasSurface: false,
            inputTransactionActive: false,
            feedAnswerBegan: false
        )
        MailboxDoorbellSequence.apply(start: refused, ledger: &ledger, now: now, epoch: "1|prompt")
        XCTAssertEqual(refused, .fail("unavailable"))
        XCTAssertFalse(ledger.inFlight)
        XCTAssertFalse(ledger.rung(in: "1|prompt"))
        XCTAssertEqual(ledger.rings(at: now), 0)

        ledger.reserve()
        let typed = MailboxDoorbellSequence.start(
            hasSurface: true,
            inputTransactionActive: false,
            feedAnswerBegan: true
        )
        MailboxDoorbellSequence.apply(start: typed, ledger: &ledger, now: now, epoch: "1|prompt")
        XCTAssertEqual(typed, .type)
        XCTAssertTrue(ledger.rung(in: "1|prompt"))
        XCTAssertEqual(ledger.rings(at: now), 1)
    }

    func testStrandedInvitationLooksAgainAndAnEditStops() {
        XCTAssertEqual(
            MailboxDoorbellSequence.rearmAfterPasteFailure(
                outcome: .pastedNotSubmitted,
                state: .draft,
                composer: MailboxDoorbell.text
            ),
            .after(MailboxDoorbellSequence.shortRecheck)
        )
        XCTAssertEqual(
            MailboxDoorbellSequence.rearmAfterPasteFailure(
                outcome: .pastedNotSubmitted,
                state: .draft,
                composer: "operator draft"
            ),
            .none
        )
        XCTAssertEqual(
            MailboxDoorbellSequence.rearmAfterPasteFailure(
                outcome: .targetLost,
                state: nil,
                composer: nil
            ),
            .none
        )
    }

    // MARK: - Seam guards

    /// W1. A changed composer refuses the Return. The compare is inside the seam.
    func testPreReturnRefusesAChangedComposer() {
        XCTAssertEqual(
            MailboxDoorbellSequence.preReturn(
                rowIsCurrent: true,
                operatorInputUnchanged: true,
                agentOwnsTerminal: true,
                captured: true,
                prompt: .draft,
                composer: "operator draft"
            ),
            .pastedNotSubmitted
        )
        XCTAssertNil(MailboxDoorbellSequence.preReturn(
            rowIsCurrent: true,
            operatorInputUnchanged: true,
            agentOwnsTerminal: true,
            captured: true,
            prompt: .draft,
            composer: MailboxDoorbell.text
        ))
        XCTAssertEqual(
            MailboxDoorbellSequence.preReturn(
                rowIsCurrent: true,
                operatorInputUnchanged: true,
                agentOwnsTerminal: false,
                captured: true,
                prompt: .draft,
                composer: MailboxDoorbell.text
            ),
            .targetLost
        )
    }

    func testPreReturnRefusesWhenCodexStartsANewTurnDuringPasteDelay() {
        XCTAssertEqual(
            MailboxDoorbellSequence.preReturn(
                rowIsCurrent: true,
                operatorInputUnchanged: true,
                agentOwnsTerminal: true,
                captured: true,
                prompt: .draft,
                composer: MailboxDoorbell.text,
                journalTurnOpen: true
            ),
            .pastedNotSubmitted
        )
    }

    func testPreReturnRefusesDuringCodexInterruptionTransition() {
        XCTAssertEqual(
            MailboxDoorbellSequence.preReturn(
                rowIsCurrent: true,
                operatorInputUnchanged: true,
                agentOwnsTerminal: true,
                captured: true,
                prompt: .draft,
                composer: MailboxDoorbell.text,
                journalInterruptionSettling: true
            ),
            .pastedNotSubmitted
        )
    }

    func testBusyInputTransactionSchedulesAnotherMailboxLook() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        var gate = gateAt(11)
        gate.inputTransactionActive = true
        let captures = Box<[Bool]>([])
        var rechecks = 0
        let admitted = MailboxStdinDelivery.deliver(
            state: state,
            surfaceId: surface,
            entry: entry(id: "during-input-transaction"),
            gate: gate,
            logEvicted: { _ in },
            ringInput: emptyScreen(captures),
            noteInputTransactionHeld: { rechecks += 1 }
        )
        guard case .buffered = admitted else { return XCTFail("expected a buffer, got \(admitted)") }
        XCTAssertEqual(rechecks, 1)
        XCTAssertEqual(captures.value, [], "do not read or ring while another input owns the slot")
        XCTAssertEqual(state.buffer.pendingCount(surfaceId: surface), 1)
    }

    func testPreReturnRefusesAnOperatorKeystrokeDuringPasteDelay() {
        XCTAssertEqual(
            MailboxDoorbellSequence.preReturn(
                rowIsCurrent: true,
                operatorInputUnchanged: false,
                agentOwnsTerminal: true,
                captured: true,
                prompt: .draft,
                composer: MailboxDoorbell.text
            ),
            .pastedNotSubmitted
        )
    }

    /// W3. The inbox check drops only snapshot ids that are gone.
    func testInboxCheckDropsOnlyGoneIds() {
        let dropped = MailboxDoorbellSequence.droppedIds(
            snapshot: ["a", "b", "c"],
            stillPending: ["b"]
        )
        XCTAssertEqual(dropped, ["a", "c"])
        XCTAssertFalse(dropped.contains("b"))
    }

    /// W5. Starting a ring records the attempt. Skipping the record leaves
    /// the cap and the idle period unused.
    func testTypeRecordsAnAttempt() {
        var ledger = MailboxDoorbell.Ledger()
        let now = Date(timeIntervalSince1970: 40)
        MailboxDoorbellSequence.apply(start: .type, ledger: &ledger, now: now, epoch: "9|prompt")
        XCTAssertEqual(ledger.rings(at: now), 1)
        XCTAssertTrue(ledger.rung(in: "9|prompt"))
    }

    /// A new unread id starts at 5 seconds, including after the old series
    /// has passed its 10 minutes. The same ids stay on the 60 second look.
    func testNewMailRestartsADraftSeries() {
        let start = Date(timeIntervalSince1970: 0)
        let first = MailboxDoorbellSequence.nextDraftRecheck(
            watch: nil,
            epoch: "1|prompt",
            unreadIds: ["a"],
            now: start
        )
        let during = MailboxDoorbellSequence.nextDraftRecheck(
            watch: first.watch,
            epoch: "1|prompt",
            unreadIds: ["a", "b"],
            now: start.addingTimeInterval(5)
        )
        XCTAssertEqual(during.rearm, .after(MailboxDoorbellSequence.draftRecheckDelays[0]))
        XCTAssertEqual(during.watch?.startedAt, start.addingTimeInterval(5))
        XCTAssertEqual(during.watch?.ids, ["a", "b"])

        let (watch, end) = exhaustedDraftWatch(epoch: "1|prompt", unreadIds: ["a"], start: start)
        XCTAssertEqual(watch?.exhausted, true)
        let later = end.addingTimeInterval(1_800)
        let fresh = MailboxDoorbellSequence.plan(
            decision: .skip(reason: "draft"),
            attempts: [],
            now: later,
            busyExhausted: false,
            strandedDoorbell: false,
            draftWatch: watch,
            epoch: "1|prompt",
            unreadIds: ["b"]
        )
        XCTAssertEqual(fresh.rearm, .after(MailboxDoorbellSequence.draftRecheckDelays[0]))
        XCTAssertEqual(fresh.draftWatch?.ids, ["b"])
        XCTAssertEqual(fresh.draftWatch?.startedAt, later)
        XCTAssertEqual(fresh.draftWatch?.exhausted, false)

        let same = MailboxDoorbellSequence.plan(
            decision: .skip(reason: "draft"),
            attempts: [],
            now: later,
            busyExhausted: false,
            strandedDoorbell: false,
            draftWatch: watch,
            epoch: "1|prompt",
            unreadIds: ["a"]
        )
        XCTAssertEqual(same.rearm, .after(MailboxDoorbellSequence.draftRecheckInterval))
        XCTAssertEqual(same.draftWatch?.ids, ["a"])
    }

    /// Mail that was read leaves its watch behind. The next envelope, held
    /// by a draft in the same idle period, gets its own 5 second look.
    func testStaleWatchDoesNotShortenTheNextEnvelope() {
        let start = Date(timeIntervalSince1970: 0)
        let first = MailboxDoorbellSequence.nextDraftRecheck(
            watch: nil,
            epoch: "1|prompt",
            unreadIds: ["a"],
            now: start
        )
        XCTAssertEqual(first.rearm, .after(5))
        let later = start.addingTimeInterval(660)
        let plan = MailboxDoorbellSequence.plan(
            decision: .skip(reason: "draft"),
            attempts: [],
            now: later,
            busyExhausted: false,
            strandedDoorbell: false,
            draftWatch: first.watch,
            epoch: "1|prompt",
            unreadIds: ["b"]
        )
        XCTAssertEqual(plan.rearm, .after(MailboxDoorbellSequence.draftRecheckDelays[0]))
        XCTAssertEqual(plan.draftWatch?.startedAt, later)
        XCTAssertEqual(plan.draftWatch?.ids, ["b"])
        XCTAssertEqual(plan.draftWatch?.steps, 1)
    }

    /// Past the bound, the same draft keeps a 60 second look. Clearing the
    /// composer rings on that look and drops the watch.
    func testLongDraftRingsOnceTheComposerClears() {
        let start = Date(timeIntervalSince1970: 0)
        let (watch, end) = exhaustedDraftWatch(epoch: "1|prompt", unreadIds: ["a"], start: start)
        var held = MailboxDoorbell.Input()
        held.unreadIds = ["a"]
        held.prompt = .draft
        held.epoch = "1|prompt"
        let still = MailboxDoorbellSequence.plan(
            decision: MailboxDoorbell.decide(held),
            attempts: [],
            now: end,
            busyExhausted: false,
            strandedDoorbell: false,
            draftWatch: watch,
            epoch: held.epoch,
            unreadIds: ["a"]
        )
        XCTAssertEqual(still.rearm, .after(MailboxDoorbellSequence.draftRecheckInterval))

        var cleared = held
        cleared.prompt = .empty
        let decision = MailboxDoorbell.decide(cleared)
        XCTAssertEqual(decision, .ring)
        let plan = MailboxDoorbellSequence.plan(
            decision: decision,
            attempts: [],
            now: end,
            busyExhausted: false,
            strandedDoorbell: false,
            draftWatch: still.draftWatch,
            epoch: cleared.epoch,
            unreadIds: ["a"]
        )
        XCTAssertEqual(plan.arrival, .ring)
        XCTAssertEqual(plan.rearm, .none)
        XCTAssertNil(plan.draftWatch)
    }

    /// An empty live set drops the watch. Mail that is still unread keeps it.
    func testPruneDropsAWatchWhenNoMailRemains() {
        let watch = MailboxDoorbellSequence.DraftWatch(
            startedAt: Date(timeIntervalSince1970: 0),
            steps: 1,
            epoch: "1|prompt",
            ids: ["a"],
            exhausted: false
        )
        XCTAssertNil(MailboxDoorbellSequence.draftWatchAfterPrune(watch: watch, liveIds: []))
        XCTAssertEqual(
            MailboxDoorbellSequence.draftWatchAfterPrune(watch: watch, liveIds: ["a"]),
            watch
        )
    }

    /// Submit coverage and the unread ids the idle path names. Breaking
    /// either seam rings a covered envelope again.
    func testSubmitRecordsTheQueuedIdsTheIdlePathNames() {
        let entries = [entry(id: "a"), entry(id: "b")]
        let ids = MailboxDoorbellSequence.unreadIds(in: entries)
        XCTAssertEqual(ids, ["a", "b"])

        var ledger = MailboxDoorbell.Ledger()
        ledger.draftWatch = MailboxDoorbellSequence.DraftWatch(
            startedAt: Date(timeIntervalSince1970: 0),
            steps: 2,
            epoch: "1|prompt",
            ids: ["a"],
            exhausted: false
        )
        MailboxDoorbellSequence.coverAfterSubmit(ledger: &ledger, unread: ids)
        XCTAssertEqual(ledger.coveredIds, ["a", "b"])
        XCTAssertNil(ledger.draftWatch)

        var base = MailboxDoorbell.Input()
        base.prompt = .empty
        base.rungThisEpoch = false
        base.epoch = "2|prompt"
        let named = MailboxDoorbellSequence.namingUnread(
            base,
            entries: entries,
            coveredIds: ledger.coveredIds
        )
        XCTAssertEqual(named.unreadIds, ["a", "b"])
        XCTAssertEqual(named.coveredIds, ["a", "b"])
        XCTAssertEqual(MailboxDoorbell.decide(named), .skip(reason: "already_covered"))
        XCTAssertFalse(MailboxDoorbell.needsPrompt(named))

        var unnamed = base
        unnamed.coveredIds = ledger.coveredIds
        XCTAssertEqual(MailboxDoorbell.decide(unnamed), .ring)
    }

    private func exhaustedDraftWatch(
        epoch: String,
        unreadIds: Set<String>,
        start: Date
    ) -> (MailboxDoorbellSequence.DraftWatch?, Date) {
        var watch: MailboxDoorbellSequence.DraftWatch?
        var now = start
        for _ in 0..<40 {
            let step = MailboxDoorbellSequence.nextDraftRecheck(
                watch: watch,
                epoch: epoch,
                unreadIds: unreadIds,
                now: now
            )
            watch = step.watch
            guard case .after(let delay) = step.rearm else { break }
            now = now.addingTimeInterval(delay)
            if watch?.exhausted == true { break }
        }
        return (watch, now)
    }
}

/// C11-414 and C11-400 K/M/G. A held composer (a draft, an unreadable
/// prompt, or the stranded doorbell line) looks again on one bounded series:
/// 5, 15, 30 s, then every 60 s. Every look is named so it can be logged.
final class HeldComposerSeriesTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)

    private func plan(
        _ decision: MailboxDoorbell.Decision,
        stranded: Bool = false,
        watch: MailboxDoorbellSequence.DraftWatch? = nil,
        epoch: String = "1|prompt",
        ids: Set<String> = ["a"],
        at now: Date? = nil
    ) -> MailboxDoorbellSequence.Plan {
        MailboxDoorbellSequence.plan(
            decision: decision,
            attempts: [],
            now: now ?? start,
            busyExhausted: false,
            strandedDoorbell: stranded,
            draftWatch: watch,
            epoch: epoch,
            unreadIds: ids
        )
    }

    /// Follows a held skip for `looks` looks and returns the delays.
    private func series(
        _ decision: MailboxDoorbell.Decision,
        stranded: Bool = false,
        looks: Int
    ) -> (delays: [TimeInterval], relooks: [String?], watch: MailboxDoorbellSequence.DraftWatch?) {
        var watch: MailboxDoorbellSequence.DraftWatch?
        var now = start
        var delays: [TimeInterval] = []
        var relooks: [String?] = []
        for _ in 0..<looks {
            let step = plan(decision, stranded: stranded, watch: watch, at: now)
            watch = step.draftWatch
            relooks.append(step.relook)
            guard case .after(let delay) = step.rearm else { break }
            delays.append(delay)
            now = now.addingTimeInterval(delay)
        }
        return (delays, relooks, watch)
    }

    /// C11-710: a paused panel takes no input, so the pause is the hold: named before any screen is read, and
    /// looked at again on the held series until it lifts. It used to fail each ring and schedule nothing, so the
    /// mail waited for the next envelope and `fleet` kept the last reason it had logged.
    func testAPausedPanelIsAHoldWithItsOwnNameOnTheHeldSeries() {
        var paused = MailboxDoorbell.Input()
        paused.unreadIds = ["a"]
        paused.inputPaused = true
        paused.prompt = nil
        XCTAssertEqual(MailboxDoorbell.decide(paused), .skip(reason: "input_paused"))
        XCTAssertFalse(MailboxDoorbell.needsPrompt(paused), "nothing can be typed: no screen read is spent on it")
        // The pause outranks what the composer holds and whether this idle period was rung.
        paused.prompt = .draft
        paused.rungThisEpoch = true
        paused.strandedPending = true
        XCTAssertEqual(MailboxDoorbell.decide(paused), .skip(reason: "input_paused"))
        XCTAssertEqual(MailboxDoorbellSequence.look(paused, composer: .matches, busyExhausted: false),
                       .decide(.skip(reason: "input_paused")), "a paused panel's stranded line gets no Return")
        // A native route types nothing into the terminal, so the pause does not hold it.
        var native = paused
        native.nativeRoute = true
        native.rungThisEpoch = false
        XCTAssertEqual(MailboxDoorbell.decide(native), .ring)

        // Mail a submitted ring already covered is delivered and only waits to be read. A pause that lands
        // afterwards (someone else's cut write) holds nothing: no ring would type for that mail again, so it
        // must not read as held or start the held looks.
        var covered = MailboxDoorbell.Input()
        covered.unreadIds = ["a"]
        covered.coveredIds = ["a"]
        covered.inputPaused = true
        covered.prompt = nil
        XCTAssertEqual(MailboxDoorbell.decide(covered), .skip(reason: "already_covered"))
        covered.rungThisEpoch = true
        XCTAssertEqual(MailboxDoorbell.decide(covered), .skip(reason: "once_per_idle"))
        // One new envelope beside the covered one is held by the pause, and the row names that envelope.
        covered.unreadIds = ["a", "b"]
        XCTAssertEqual(MailboxDoorbell.decide(covered), .skip(reason: "input_paused"))
        let queued = ["a", "b"].map {
            MailboxStdinBuffer.Entry(id: $0, recipientName: "watcher", block: "<c11-msg/>",
                                     bufferedAt: Date(timeIntervalSince1970: 1_000))
        }
        XCTAssertEqual(MailboxDoorbellSequence.relookEntry(queued, relook: "input_paused", coveredIds: ["a"])?.id, "b")
        XCTAssertNil(MailboxDoorbellSequence.relookEntry(queued, relook: "input_paused", coveredIds: ["a", "b"]))
        XCTAssertEqual(MailboxDoorbellSequence.relookEntry(queued, relook: "draft", coveredIds: ["a"])?.id, "a",
                       "a draft holds every unread envelope, as before")

        let run = series(.skip(reason: "input_paused"), looks: 40)
        XCTAssertEqual(Array(run.delays.prefix(3)), [5, 15, 30])
        XCTAssertTrue(run.relooks.allSatisfy { $0 == "input_paused" })
        XCTAssertEqual(MailboxHoldNotice.sentence(outcome: "doorbell_skipped", reason: "input_paused"),
                       "held: the panel's input is paused after an interrupted write; c11 looks again when the pause lifts")
        // The pause is not a draft: the drawer's "held behind a draft" count stays at zero.
        XCTAssertEqual(MailboxHoldNotice.draftHoldCount(relook: "input_paused", queued: 3), 0)

        // Once it lifts, the same look decides on the composer again.
        var lifted = paused
        lifted.inputPaused = false
        lifted.rungThisEpoch = false
        lifted.strandedPending = false
        lifted.prompt = .empty
        XCTAssertEqual(MailboxDoorbell.decide(lifted), .ring)
    }

    /// C11-414 part 2: an unreadable prompt used to wait for the next envelope.
    func testUnknownPromptLooksAgainOnTheHeldSeries() {
        let run = series(.skip(reason: "unknown_prompt"), looks: 40)
        XCTAssertEqual(run.delays.count, 40)
        XCTAssertEqual(Array(run.delays.prefix(3)), [5, 15, 30])
        XCTAssertTrue(run.delays.dropFirst(3).allSatisfy { $0 == 60 })
        XCTAssertTrue(run.relooks.allSatisfy { $0 == "unknown_prompt" })
        XCTAssertEqual(run.watch?.exhausted, true)
    }

    /// The unknown series ends on a ring, on no unread mail, on covered mail,
    /// and on a closed gate. It never rings on its own.
    func testUnknownSeriesEndsOnEveryOtherDecision() {
        let watch = series(.skip(reason: "unknown_prompt"), looks: 3).watch
        for decision: MailboxDoorbell.Decision in [
            .ring, .skip(reason: "no_mail"), .skip(reason: "already_covered"),
            .skip(reason: "gate_closed"), .skip(reason: "once_per_idle"),
        ] {
            let next = plan(decision, watch: watch)
            XCTAssertEqual(next.rearm, .none, "\(decision)")
            XCTAssertNil(next.draftWatch, "\(decision)")
            XCTAssertNil(next.relook, "\(decision)")
        }
    }

    /// An unreadable prompt that becomes a draft, or back, keeps one series.
    func testDraftAndUnknownShareOneSeries() {
        let first = plan(.skip(reason: "unknown_prompt"))
        XCTAssertEqual(first.rearm, .after(5))
        let second = plan(.skip(reason: "draft"), watch: first.draftWatch, at: start.addingTimeInterval(5))
        XCTAssertEqual(second.rearm, .after(15))
        let third = plan(.skip(reason: "unknown_prompt"), watch: second.draftWatch, at: start.addingTimeInterval(20))
        XCTAssertEqual(third.rearm, .after(30))
    }

    func testDialogKeepsLookingUntilTheComposerChanges() {
        let run = series(.skip(reason: "dialog"), looks: 40)
        XCTAssertEqual(run.delays.count, 40)
        XCTAssertEqual(Array(run.delays.prefix(3)), [5, 15, 30])
        XCTAssertTrue(run.delays.dropFirst(3).allSatisfy { $0 == 60 })
        XCTAssertTrue(run.relooks.allSatisfy { $0 == "dialog" })
        XCTAssertEqual(plan(.ring, watch: run.watch).rearm, .none)
        XCTAssertNil(plan(.ring, watch: run.watch).draftWatch)
    }

    /// C11-400 K: a composer still holding the doorbell line used to look
    /// again every 0.5 s with no bound. It is on the held series now.
    func testStrandedDoorbellLineLooksAgainOnTheBoundedSeries() {
        let run = series(.skip(reason: "draft"), stranded: true, looks: 40)
        XCTAssertEqual(Array(run.delays.prefix(3)), [5, 15, 30])
        XCTAssertTrue(run.delays.allSatisfy { $0 >= 5 })
        XCTAssertTrue(run.relooks.allSatisfy { $0 == "stranded" })
        XCTAssertFalse(run.delays.contains(MailboxDoorbellSequence.shortRecheck))
    }

    /// Once the stranded line is cleared the next look rings, and the series ends.
    func testClearedStrandedLineRingsOnTheNextLook() {
        let held = plan(.skip(reason: "draft"), stranded: true)
        var cleared = MailboxDoorbell.Input()
        cleared.unreadIds = ["a"]
        cleared.prompt = .empty
        let decision = MailboxDoorbell.decide(cleared)
        XCTAssertEqual(decision, .ring)
        let next = plan(decision, watch: held.draftWatch, at: start.addingTimeInterval(5))
        XCTAssertEqual(next.arrival, .ring)
        XCTAssertEqual(next.rearm, .none)
        XCTAssertNil(next.draftWatch)
    }

    /// A Return refused mid-paste (a turn opened, the journal lagged) left the
    /// whole line in the composer, and nothing ever pressed Return on it. The
    /// next look at an idle prompt submits it, even in the same idle period.
    func testStrandedLineIsSubmittedOnAnIdleLook() {
        var input = MailboxDoorbell.Input()
        input.unreadIds = ["a"]
        input.rungThisEpoch = true
        input.strandedPending = true
        input.prompt = nil
        XCTAssertFalse(MailboxDoorbell.needsPrompt(input))
        XCTAssertTrue(MailboxDoorbellSequence.needsStrandedLook(input))

        input.prompt = .draft
        XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "once_per_idle"))
        XCTAssertEqual(MailboxDoorbellSequence.look(input, composer: .matches, busyExhausted: false), .submitStranded)

        // A new idle period reads the prompt on the ordinary path.
        input.rungThisEpoch = false
        input.strandedPending = false
        XCTAssertEqual(MailboxDoorbellSequence.look(input, composer: .matches, busyExhausted: false), .submitStranded)
    }

    /// Without a refused Return in this idle period, once-per-idle stands and
    /// the prompt is not read.
    func testOncePerIdleStandsWithoutAStrandedLine() {
        var input = MailboxDoorbell.Input()
        input.unreadIds = ["a"]
        input.rungThisEpoch = true
        input.prompt = nil
        XCTAssertFalse(MailboxDoorbellSequence.needsStrandedLook(input))
        XCTAssertEqual(
            MailboxDoorbellSequence.look(input, composer: nil, busyExhausted: false),
            .decide(.skip(reason: "once_per_idle"))
        )
    }

    /// Only the whole line read back exactly is submitted. A prefix stays on
    /// the held series; an edit or a cleared composer stops at once-per-idle.
    func testStrandedSubmitNeedsTheWholeLine() {
        var input = MailboxDoorbell.Input()
        input.unreadIds = ["a"]
        input.rungThisEpoch = true
        input.strandedPending = true
        input.prompt = .draft
        let prefix = MailboxDoorbellSequence.look(input, composer: .notVisible, busyExhausted: false)
        XCTAssertEqual(prefix, .decide(.skip(reason: "draft")))
        XCTAssertEqual(
            MailboxDoorbellSequence.look(input, composer: .changed, busyExhausted: false),
            .decide(.skip(reason: "once_per_idle"))
        )
        input.prompt = .empty
        XCTAssertEqual(
            MailboxDoorbellSequence.look(input, composer: nil, busyExhausted: false),
            .decide(.skip(reason: "once_per_idle"))
        )
    }

    /// A stranded look that is held for any other reason plans from that
    /// reason, so a defer, a cap, a busy read, or a held composer looks again
    /// instead of ending at once-per-idle.
    func testHeldStrandedLookLooksAgain() {
        var base = MailboxDoorbell.Input()
        base.unreadIds = ["a"]
        base.rungThisEpoch = true
        base.strandedPending = true
        base.prompt = .draft

        var quiet = base
        quiet.focused = true
        quiet.operatorKeyAge = 1
        var settling = base
        settling.journalInterruptionSettling = true
        var capped = base
        capped.recentAttempts = MailboxDoorbell.rateCap
        var busy = base
        busy.prompt = nil

        let cases: [(String, MailboxDoorbell.Input, FeedAnswerComposerCheck?, Bool, MailboxDoorbellSequence.Rearm)] = [
            ("quiet_window", quiet, .matches, false, .after(2)),
            ("interruption", settling, .matches, false, .after(MailboxDoorbellSequence.shortRecheck)),
            ("rate_capped", capped, .matches, false, .at(start.addingTimeInterval(MailboxDoorbell.rateWindow))),
            ("busy", busy, nil, true, .after(MailboxDoorbellSequence.shortRecheck)),
            ("prefix", base, .notVisible, false, .after(5)),
        ]
        for (name, input, composer, busyExhausted, rearm) in cases {
            guard case .decide(let decision) = MailboxDoorbellSequence.look(
                input,
                composer: composer,
                busyExhausted: busyExhausted
            ) else {
                XCTFail("\(name) submitted")
                continue
            }
            let next = MailboxDoorbellSequence.plan(
                decision: decision,
                attempts: [start],
                now: start,
                busyExhausted: busyExhausted,
                strandedDoorbell: composer == .notVisible
            )
            XCTAssertEqual(next.rearm, rearm, name)
        }
    }

    /// Every other ring check still holds a stranded line.
    func testStrandedSubmitKeepsEveryOtherRingCheck() {
        var base = MailboxDoorbell.Input()
        base.unreadIds = ["a"]
        base.rungThisEpoch = true
        base.strandedPending = true
        base.prompt = .draft
        let holds: [(String, (inout MailboxDoorbell.Input) -> Void)] = [
            ("no_mail", { $0.hasUnread = false }),
            ("not_stdin", { $0.stdinDelivery = false }),
            ("opted_out", { $0.optedOut = true }),
            ("in_flight", { $0.inFlight = true }),
            ("rate_capped", { $0.recentAttempts = MailboxDoorbell.rateCap }),
            ("covered", { $0.coveredIds = ["a"] }),
            ("text_box", { $0.textBoxUnsent = true }),
            ("quiet_window", { $0.focused = true; $0.operatorKeyAge = 1 }),
            ("interruption", { $0.journalInterruptionSettling = true }),
        ]
        for (name, mutate) in holds {
            var input = base
            mutate(&input)
            XCTAssertNotEqual(
                MailboxDoorbellSequence.look(input, composer: .matches, busyExhausted: false),
                .submitStranded,
                name
            )
        }
    }

    /// A read that shows the composer without the line clears the belief; an
    /// unreadable one keeps it. A Return pressed on the line counts toward
    /// the cap, and a submit clears the belief.
    func testStrandedBeliefAndCapAccounting() {
        typealias S = MailboxDoorbellSequence
        XCTAssertTrue(S.strandedPendingAfterRead(current: false, prompt: .draft, composer: .matches))
        XCTAssertTrue(S.strandedPendingAfterRead(current: false, prompt: .draft, composer: .notVisible))
        XCTAssertFalse(S.strandedPendingAfterRead(current: true, prompt: .draft, composer: .changed))
        XCTAssertFalse(S.strandedPendingAfterRead(current: true, prompt: .empty, composer: nil))
        XCTAssertTrue(S.strandedPendingAfterRead(current: true, prompt: nil, composer: nil))
        XCTAssertTrue(S.strandedPendingAfterRead(current: true, prompt: .unknown, composer: nil))

        var ledger = MailboxDoorbell.Ledger()
        ledger.strandedPending = true
        ledger.recordStrandedReturn(at: start, epoch: "1|prompt")
        XCTAssertEqual(ledger.rings(at: start), 1)
        XCTAssertTrue(ledger.rung(in: "1|prompt"))
        XCTAssertFalse(ledger.inFlight)
        S.coverAfterSubmit(ledger: &ledger, unread: ["a"])
        XCTAssertFalse(ledger.strandedPending)
    }

    /// C11-400 M: each held look is named for its dispatch line. Other
    /// re-arms are not held looks.
    func testEveryHeldLookIsNamed() {
        XCTAssertEqual(plan(.skip(reason: "draft")).relook, "draft")
        XCTAssertEqual(plan(.skip(reason: "draft"), stranded: true).relook, "stranded")
        XCTAssertEqual(plan(.skip(reason: "unknown_prompt")).relook, "unknown_prompt")
        XCTAssertNil(plan(.deferRing(after: 2)).relook)
        XCTAssertNil(plan(.skip(reason: "rate_capped")).relook)
        XCTAssertNil(MailboxDoorbellSequence.plan(
            decision: .skip(reason: "unavailable"), attempts: [], now: start,
            busyExhausted: true, strandedDoorbell: false
        ).relook)
    }

    func testRecheckLineCarriesReasonAndNextDelay() throws {
        let line = MailboxDispatchLog.serialize(
            event: .doorbellRecheck(id: "A", recipient: "watcher", reason: "unknown_prompt", nextMs: 15_000),
            at: Date(timeIntervalSince1970: 0)
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.dropLast().utf8)) as? [String: Any])
        XCTAssertEqual(obj["event"] as? String, "handler")
        XCTAssertEqual(obj["handler"] as? String, "stdin")
        XCTAssertEqual(obj["id"] as? String, "A")
        XCTAssertEqual(obj["outcome"] as? String, "doorbell_recheck")
        XCTAssertEqual(obj["reason"] as? String, "unknown_prompt")
        XCTAssertEqual(obj["next_ms"] as? Int, 15_000)
    }

    /// C11-400 G, adopted from the C11-405 verify probes: mail a submitted
    /// ring already covered is skipped before a text-box draft is considered,
    /// so it starts no held series.
    func testRV405CoveredBeatsTextBoxDraft() {
        var input = MailboxDoorbell.Input()
        input.unreadIds = ["a"]
        input.coveredIds = ["a"]
        input.textBoxUnsent = true
        input.prompt = nil
        XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "already_covered"))
        let covered = plan(MailboxDoorbell.decide(input))
        XCTAssertEqual(covered.rearm, .none)
        XCTAssertNil(covered.draftWatch)
    }
}

final class MailboxNativeDoorbellTests: XCTestCase {
    func testOpenCodeRouteRequiresMatchingHarnessAndProcess() throws {
        let route = try XCTUnwrap(MailboxNativeDoorbell.Route(rawValue: "opencode_plugin"))
        let reg = MailboxNativeDoorbell.Registration(id: UUID(), panelID: UUID(), agentPID: 123,
            processStart: 456, sessionID: UUID().uuidString, route: route, canQueue: false,
            supportsAttemptReplay: true)
        let process = MailboxStdinBuffer.AgentProcess(pid: 123, startTime: 456)
        XCTAssertTrue(reg.matches(process: process, kind: "opencode"))
        XCTAssertFalse(reg.canQueue)
        XCTAssertTrue(reg.supportsAttemptReplay)
        for kind in ["pi", "codex", "claude", "grok"] {
            XCTAssertFalse(reg.matches(process: process, kind: kind))
        }
        XCTAssertFalse(reg.matches(process: .init(pid: 124, startTime: 456), kind: "opencode"))
        XCTAssertFalse(reg.matches(process: .init(pid: 123, startTime: 457), kind: "opencode"))
        XCTAssertFalse(reg.matches(process: nil, kind: "opencode"))
    }

    func testGrokLeaderRouteRequiresMatchingHarnessAndProcess() throws {
        let route = try XCTUnwrap(MailboxNativeDoorbell.Route(rawValue: "grok_leader"))
        let reg = MailboxNativeDoorbell.Registration(id: UUID(), panelID: UUID(), agentPID: 123,
            processStart: 456, sessionID: UUID().uuidString, route: route, canQueue: false)
        let process = MailboxStdinBuffer.AgentProcess(pid: 123, startTime: 456)
        XCTAssertTrue(reg.matches(process: process, kind: "grok"))
        for kind in ["pi", "codex", "claude", "opencode", "omp"] {
            XCTAssertFalse(reg.matches(process: process, kind: kind))
        }
        XCTAssertFalse(reg.matches(process: .init(pid: 124, startTime: 456), kind: "grok"))
        XCTAssertFalse(reg.matches(process: .init(pid: 123, startTime: 457), kind: "grok"))
        XCTAssertFalse(reg.matches(process: nil, kind: "grok"))
    }

    func testAcceptedCoverageResetsOnlyForANewTUIProcess() {
        let original = MailboxStdinBuffer.AgentProcess(pid: 123, startTime: 456)
        XCTAssertFalse(MailboxNativeDoorbell.shouldResetCoverage(previousProcess: original, currentProcess: original),
                       "a new OpenCode root in the same TUI keeps its accepted unread IDs covered")
        XCTAssertFalse(MailboxNativeDoorbell.shouldResetCoverage(previousProcess: original, currentProcess: nil),
                       "a brief stream disconnect must not lose process identity")
        XCTAssertTrue(MailboxNativeDoorbell.shouldResetCoverage(previousProcess: nil, currentProcess: original))
        XCTAssertTrue(MailboxNativeDoorbell.shouldResetCoverage(
            previousProcess: original, currentProcess: .init(pid: 124, startTime: 456)))
        XCTAssertTrue(MailboxNativeDoorbell.shouldResetCoverage(
            previousProcess: original, currentProcess: .init(pid: 123, startTime: 457)),
            "PID reuse is a new TUI process")
    }

    func testAmbiguousOpenCodeAttemptKeepsItsExactEnvelopeSnapshot() {
        let process = MailboxStdinBuffer.AgentProcess(pid: 123, startTime: 456)
        let attempt = MailboxNativeDoorbell.Attempt(id: UUID(), process: process, ids: ["mail-a"])
        XCTAssertEqual(MailboxNativeDoorbell.reusableAttempt(attempt, process: process,
            unreadIDs: ["mail-a", "mail-b"]), attempt,
            "new mail cannot be folded into an attempt whose prompt result is ambiguous")
        XCTAssertNil(MailboxNativeDoorbell.reusableAttempt(attempt,
            process: .init(pid: 124, startTime: 456), unreadIDs: ["mail-a", "mail-b"]),
            "a different TUI process must retry unread mail with a fresh attempt")
        XCTAssertNil(MailboxNativeDoorbell.reusableAttempt(attempt, process: process,
            unreadIDs: ["mail-b"]), "an attempt with no still-unread envelope is no longer reusable")
    }

    /// C11H-184: an agent hc reports but c11 has not confirmed is a wait,
    /// not a panel c11 cannot ring.
    func testUnconfirmedOwnershipIsItsOwnClosedGateReason() {
        let panel = UUID(), state = MailboxStdinBufferStore()
        state.buffer.noteAgentAttached(surfaceId: panel, at: Date())
        XCTAssertEqual(MailboxStdinDelivery.closedGateReason(state: state, surfaceId: panel,
            gate: .init(ownsTerminal: false)), "agent_not_foreground")
        XCTAssertEqual(MailboxStdinDelivery.closedGateReason(state: state, surfaceId: panel,
            gate: .init(ownsTerminal: false, ownershipPending: true)), "agent_unconfirmed")
    }

    private func inlineRegistration() -> MailboxNativeDoorbell.Registration {
        .init(id: UUID(), panelID: UUID(), agentPID: 123, processStart: 456, sessionID: UUID().uuidString,
              route: .claudeInbox, canQueue: false, supportsInlineMail: true)
    }

    private func frame(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    /// A Claude bridge that outlived a relaunch reports the envelopes of a
    /// delivery this process never sent; they go to Workspace to claim.
    func testCarriedAcceptanceForAnUnknownDeliveryNamesItsEnvelopes() {
        let broker = MailboxNativeDoorbell(), reg = inlineRegistration()
        var carried: [[String]] = []
        broker.carriedAcceptance = { registration, ids in
            XCTAssertEqual(registration.id, reg.id)
            carried.append(ids)
        }
        broker.register(reg, write: { _ in true }, close: {})
        defer { broker.disconnect(reg) }
        let ids = ["01M6HZ7FRRAB13BQZTPFRJXV76", "01M6HZ7MQW60S6SNAMV5S3HXN7"]
        broker.consume(frame(["type": "accepted", "delivery_id": UUID().uuidString, "carried": true, "ids": ids]),
                       registration: reg)
        XCTAssertEqual(carried, [ids])
        broker.consume(frame(["type": "accepted", "delivery_id": UUID().uuidString, "carried": true,
                              "ids": ["../escape"]]), registration: reg)
        broker.consume(frame(["type": "accepted", "delivery_id": UUID().uuidString, "ids": ids]), registration: reg)
        XCTAssertEqual(carried, [ids], "a malformed id names nothing, and an uncarried acceptance is ordinary")
    }

    /// A reconnected bridge's hold reaches Workspace; a non-inline route's does not.
    func testHoldingFrameNamesTheEnvelopesABridgeStillHolds() {
        let broker = MailboxNativeDoorbell(), reg = inlineRegistration(), plain = registration(route: .claudeInbox)
        var held: [[String]] = []
        broker.carriedHold = { _, ids in held.append(ids) }
        broker.register(reg, write: { _ in true }, close: {})
        defer { broker.disconnect(reg) }
        let ids = ["01M6HZ7FRRAB13BQZTPFRJXV76"]
        broker.consume(frame(["type": "holding", "delivery_id": UUID().uuidString, "ids": ids]), registration: reg)
        broker.consume(frame(["type": "holding", "delivery_id": UUID().uuidString, "ids": ids]), registration: plain)
        XCTAssertEqual(held, [ids])
    }

    /// Carried ids the buffer does not know are found in any of the panel's
    /// inboxes: a moved panel's mail stays where it arrived.
    func testCarriedSourcesFindAMovedPanelsMailInItsFirstInbox() throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("c11-carried-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: state) }
        let panel = UUID(), here = UUID(), arrived = UUID()
        let old = MailboxLayout.inboxURL(state: state, workspaceId: arrived, panelId: panel)
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: old.appendingPathComponent(MailboxLayout.envelopeFilename(id: "01M6HZ7FRRAB13BQZTPFRJXV76")))
        let sources = Workspace.carriedInlineSources(ids: ["01M6HZ7FRRAB13BQZTPFRJXV76", "01M6HZ7MQW60S6SNAMV5S3HXN7"],
                                                     stateURL: state, panelId: panel, preferredWorkspace: here)
        XCTAssertEqual(sources, [MailboxInlineBatch.Source(id: "01M6HZ7FRRAB13BQZTPFRJXV76", inbox: old)],
                       "found where it arrived; an id in no inbox names nothing")
    }

    /// A route that never asked for inline mail cannot claim by id.
    func testCarriedAcceptanceNeedsAnInlineClaudeRoute() {
        let broker = MailboxNativeDoorbell(), reg = registration(route: .claudeInbox)
        var carried = 0
        broker.carriedAcceptance = { _, _ in carried += 1 }
        broker.register(reg, write: { _ in true }, close: {})
        defer { broker.disconnect(reg) }
        broker.consume(frame(["type": "accepted", "delivery_id": UUID().uuidString, "carried": true,
                              "ids": ["01M6HZ7FRRAB13BQZTPFRJXV76"]]), registration: reg)
        XCTAssertEqual(carried, 0)
    }

    /// Inline frames name their envelopes so a surviving bridge can report them.
    func testInlineDeliveryFrameNamesItsEnvelopes() {
        let broker = MailboxNativeDoorbell(), reg = inlineRegistration()
        let sent = expectation(description: "inline frame")
        let asked = Int64(Date().timeIntervalSince1970 * 1000)
        broker.register(reg, write: { frame in
            if frame["type"] as? String == "deliver" {
                XCTAssertEqual(frame["inline"] as? Bool, true)
                XCTAssertEqual(frame["ids"] as? [String], ["01M6HZ7FRRAB13BQZTPFRJXV76"])
                let sentAt = (frame["sent_at_ms"] as? NSNumber)?.int64Value ?? 0
                XCTAssertGreaterThanOrEqual(sentAt, asked, "a consumer that reads this late has to see it")
                XCTAssertLessThanOrEqual(sentAt, Int64(Date().timeIntervalSince1970 * 1000))
                sent.fulfill()
            }
            return true
        }, close: {})
        defer { broker.disconnect(reg) }
        broker.deliver(reg, timeout: 30, inlineText: "<c11-msg/>", inlineIDs: ["01M6HZ7FRRAB13BQZTPFRJXV76"]) { _, _ in }
        wait(for: [sent], timeout: 10)
    }

    func testAcceptedDeliverySettlesOnlyAfterWorkspaceCallback() {
        let broker = MailboxNativeDoorbell(), reg = registration()
        let sent = expectation(description: "native invitation")
        let settledFrame = expectation(description: "workspace settlement frame")
        let lock = NSLock()
        var settlement: (() -> Void)?
        var settledCount = 0
        broker.register(reg, write: { frame in
            if frame["type"] as? String == "deliver" { sent.fulfill() }
            if frame["type"] as? String == "settled" {
                lock.lock(); settledCount += 1; lock.unlock()
                settledFrame.fulfill()
            }
            return true
        }, close: {})
        defer { broker.disconnect(reg) }
        let request = broker.deliver(reg, timeout: 30) { result, finish in
            XCTAssertEqual(result, .accepted(late: false))
            settlement = finish
        }
        wait(for: [sent], timeout: 10)
        broker.resolve(reg, requestID: request, result: .accepted(late: false))
        lock.lock(); let beforeWorkspace = settledCount; lock.unlock()
        XCTAssertEqual(beforeWorkspace, 0, "the acceptance frame alone cannot confirm Workspace coverage")
        settlement?()
        wait(for: [settledFrame], timeout: 10)
        lock.lock(); let afterWorkspace = settledCount; lock.unlock()
        XCTAssertEqual(afterWorkspace, 1)
    }

    func testAlreadyAdmittedReplayCarriesStableAttemptAndSettlesCoverage() throws {
        let broker = MailboxNativeDoorbell(), reg = registration(route: .opencodePlugin)
        let attemptID = UUID()
        let sent = expectation(description: "attempt id sent")
        let replayed = expectation(description: "already admitted replay")
        let settledFrame = expectation(description: "replay coverage settled")
        var settleCoverage: (() -> Void)?
        broker.register(reg, write: { frame in
            if frame["type"] as? String == "deliver" {
                XCTAssertEqual(frame["attempt_id"] as? String, attemptID.uuidString)
                sent.fulfill()
            }
            if frame["type"] as? String == "settled" { settledFrame.fulfill() }
            return true
        }, close: {})
        defer { broker.disconnect(reg) }
        let request = broker.deliver(reg, attemptID: attemptID) { result, settle in
            XCTAssertEqual(result, .alreadyAdmitted)
            settleCoverage = settle
            replayed.fulfill()
        }
        wait(for: [sent], timeout: 10)
        let frame = try JSONSerialization.data(withJSONObject: [
            "type": "accepted", "delivery_id": request.uuidString, "disposition": "already_admitted",
        ])
        broker.consume(frame, registration: reg)
        wait(for: [replayed], timeout: 10)
        settleCoverage?()
        wait(for: [settledFrame], timeout: 10)
    }

    private func inlineRegistration(inline: Bool = true) -> MailboxNativeDoorbell.Registration {
        .init(id: UUID(), panelID: UUID(), agentPID: 42, processStart: 1, sessionID: "session",
              route: .claudeInbox, canQueue: false, supportsInlineMail: inline)
    }

    /// A queued offer settles the deadline without failing, so no typed
    /// doorbell follows it, and the agent's receipt still arrives afterwards.
    func testQueuedMailStaysUndeliveredUntilItsLateAcceptance() throws {
        let broker = MailboxNativeDoorbell(), reg = inlineRegistration()
        let sent = expectation(description: "inline frame sent")
        let lock = NSLock()
        var results: [MailboxNativeDoorbell.Result] = []
        var fireDeadline: (() -> Void)?
        broker.armDeadline = { _, fire in fireDeadline = fire }
        broker.register(reg, write: { frame in
            if frame["type"] as? String == "deliver" {
                XCTAssertEqual(frame["text"] as? String, "the mail")
                XCTAssertEqual(frame["inline"] as? Bool, true)
                sent.fulfill()
            }
            return true
        }, close: {})
        defer { broker.disconnect(reg) }
        let request = broker.deliver(reg, timeout: 0.1, inlineText: "the mail") { result, _ in
            lock.lock(); results.append(result); lock.unlock()
        }
        wait(for: [sent], timeout: 10)
        broker.consume(self.frame(["type": "queued", "delivery_id": request.uuidString]), registration: reg)
        try XCTUnwrap(fireDeadline)()
        broker.consume(self.frame(["type": "accepted", "delivery_id": request.uuidString]), registration: reg)
        lock.lock(); defer { lock.unlock() }
        XCTAssertEqual(results, [.queued, .accepted(late: true)], "The deadline must not fail a queued offer")
    }

    func testQueuedFrameMeansNothingToARouteWithoutInlineMail() throws {
        let broker = MailboxNativeDoorbell(), reg = inlineRegistration(inline: false)
        let failed = expectation(description: "deadline still applies")
        broker.register(reg, write: { _ in true }, close: {})
        defer { broker.disconnect(reg) }
        let request = broker.deliver(reg, timeout: 0.1) { result in
            XCTAssertEqual(result, .failed("native_timeout"))
            failed.fulfill()
        }
        broker.consume(try JSONSerialization.data(withJSONObject: ["type": "queued", "delivery_id": request.uuidString]),
                       registration: reg)
        wait(for: [failed], timeout: 10)
    }

    func testReplacementWritesRetirementFrameBeforeClosingOldStream() {
        let broker = MailboxNativeDoorbell(), old = registration()
        let retired = expectation(description: "old stream retired")
        var frame: [String: Any]?
        broker.register(old, write: { frame = $0; return true }, close: {
            XCTAssertEqual(frame?["type"] as? String, "replaced")
            retired.fulfill()
        })
        let next = registration(panel: old.panelID)
        broker.register(next, write: { _ in true }, close: {})
        wait(for: [retired], timeout: 10)
        XCTAssertEqual(broker.registration(panelID: old.panelID), next)
        broker.disconnect(next)
    }

    func testRejectedOlderClaudeBridgeWritesReplacedBeforeEOFWhenWriterQueueIsBusy() throws {
        let broker = MailboxNativeDoorbell(), panel = UUID()
        let current = claudeRegistration(panel: panel, birth: 300)
        let older = claudeRegistration(panel: panel, birth: 200)
        let writerBusy = expectation(description: "unrelated delivery occupies serial writer")
        let releaseWriter = DispatchSemaphore(value: 0)
        XCTAssertTrue(broker.register(current, write: { _ in
            writerBusy.fulfill()
            _ = releaseWriter.wait(timeout: .now() + 3)
            return true
        }, close: {}))
        defer { releaseWriter.signal(); broker.disconnect(current) }
        broker.deliver(current, timeout: 3) { _ in }
        wait(for: [writerBusy], timeout: 10)

        var sockets: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets), 0)
        guard sockets.allSatisfy({ $0 >= 0 }) else { return }
        defer { sockets.forEach { _ = Darwin.close($0) } }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(sockets[1], SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var noSignal: Int32 = 1
        _ = setsockopt(sockets[0], SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        let writer = MailboxNativeSocketWriter(sockets[0])
        XCTAssertFalse(broker.register(older, write: { frame in
            guard let data = try? JSONSerialization.data(withJSONObject: frame),
                  let line = String(data: data, encoding: .utf8) else { return false }
            return writer.write(line)
        }, close: { writer.shutdown() }))
        // The socket worker exits immediately after rejected registration.
        // An async retirement write queued behind the delivery loses this race.
        _ = Darwin.shutdown(sockets[0], SHUT_RDWR)
        var received = Data(), bytes = [UInt8](repeating: 0, count: 256)
        while true {
            let count = Darwin.read(sockets[1], &bytes, bytes.count)
            if count <= 0 { XCTAssertEqual(count, 0, "expected EOF after retirement frame"); break }
            received.append(contentsOf: bytes.prefix(count))
        }
        let frame = try XCTUnwrap(try JSONSerialization.jsonObject(with: received) as? [String: String])
        XCTAssertEqual(frame["type"], "replaced")
        XCTAssertEqual(broker.registration(panelID: panel), current)
    }

    func testNewestVerifiedClaudeBridgeKeepsItsConversationWhenOlderReconnects() async throws {
        let broker = MailboxNativeDoorbell(), store = ConversationStore(), panel = UUID()
        let current = claudeRegistration(panel: panel, birth: 300)
        let older = claudeRegistration(panel: panel, birth: 200)
        let processes: [pid_t: MailboxAgentForeground.ProcessTerminalInfo] = [
            10: nativeProcess(1, start: 100, tty: 7),
            20: nativeProcess(10, start: 200),
            30: nativeProcess(10, start: 300)
        ]
        for (pid, registration): (pid_t, MailboxNativeDoorbell.Registration) in [(30, current), (20, older)] {
            let verified = MailboxNativeDoorbell.verifiedAgent(
                peer: .init(pid: pid, startTime: registration.bridgeProcessStart), agentPID: 10,
                readProcess: { processes[$0] })
            XCTAssertEqual(verified?.startTime, registration.processStart)
            let admitted = broker.register(registration, write: { _ in true }, close: {})
            XCTAssertEqual(admitted, registration.id == current.id)
            if admitted {
                _ = await store.captureClaudeBridgeSession(surfaceId: panel.uuidString,
                    sessionID: try XCTUnwrap(registration.claudeSessionID),
                    isCurrent: { broker.registration(panelID: panel)?.id == registration.id })
            }
        }
        defer { broker.disconnect(current) }
        let owner = await store.active(for: panel.uuidString)
        XCTAssertEqual(owner?.id, current.claudeSessionID)
        XCTAssertEqual(owner?.isEligibleCausalOwner, true)
        XCTAssertEqual(broker.registration(panelID: panel), current)
    }

    func testOriginalClaudeBridgeCanReconnectWithSameKernelBirth() {
        let broker = MailboxNativeDoorbell(), panel = UUID()
        let original = claudeRegistration(panel: panel, birth: 200)
        XCTAssertTrue(broker.register(original, write: { _ in true }, close: {}))
        // Reconnect can reach the server before the old socket worker's defer.
        let reconnect = claudeRegistration(panel: panel, birth: 200, session: original.claudeSessionID!)
        XCTAssertTrue(broker.register(reconnect, write: { _ in true }, close: {}))
        broker.disconnect(original)
        XCTAssertEqual(broker.registration(panelID: panel), reconnect)
        broker.disconnect(reconnect)
    }

    private func claudeRegistration(panel: UUID, birth: UInt64, session: String = UUID().uuidString) -> MailboxNativeDoorbell.Registration {
        .init(id: UUID(), panelID: panel, agentPID: 10, processStart: 100,
              sessionID: UUID().uuidString, route: .claudeInbox, canQueue: false,
              claudeSessionID: session, bridgeProcessStart: birth)
    }

    func testAcceptanceCoversOriginalIDsWhenListenerClosesBeforeMainHop() {
        let broker = MailboxNativeDoorbell(), reg = registration()
        let sent = expectation(description: "native sent")
        var completion: MailboxNativeDoorbell.Result?
        broker.register(reg, write: { _ in sent.fulfill(); return true }, close: {})
        let request = broker.deliver(reg) { completion = $0 }
        wait(for: [sent], timeout: 10)
        broker.resolve(reg, requestID: request, result: .accepted(late: false))
        broker.disconnect(reg) // Before the queued main-actor callback executes.
        XCTAssertEqual(completion, .accepted(late: false))
        var ledger = MailboxDoorbell.Ledger()
        ledger.beginAttempt(at: Date(), epoch: "idle")
        ledger.endAttempt()
        var covered: Set<String> = []
        let shouldContinue = MailboxNativeDoorbell.recordAcceptance(["offered"], registrationID: reg.id,
            currentRegistrationID: broker.registration(panelID: reg.panelID)?.id,
            nativeCovered: &covered, ledger: &ledger)
        XCTAssertFalse(shouldContinue, "stale acceptance must not trigger another ring")
        XCTAssertEqual(covered, ["offered"])
        XCTAssertEqual(ledger.coveredIds, ["offered"], "mail arriving during the attempt stays uncovered")
        XCTAssertEqual(ledger.rungEpoch, "idle", "route-change handling owns clearing the epoch")
    }

    /// One native ring, then the ring decision for the next envelope, with
    /// `edges` run between the ring's start and its acceptance.
    private func nativeRingThenNextDecision(
        edges: (inout MailboxStdinBuffer, UUID, Date) -> Void,
        afterAcceptance: (inout MailboxStdinBuffer, UUID, Date) -> Void = { _, _, _ in }
    ) -> (rung: String, next: String, decision: MailboxDoorbell.Decision) {
        var buffer = MailboxStdinBuffer()
        var ledger = MailboxDoorbell.Ledger()
        let panel = UUID(), idleAt = Date(timeIntervalSince1970: 1_000)
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: idleAt)
        let rung = buffer.ringEpoch(surfaceId: panel)
        let startedAt = idleAt.addingTimeInterval(40)
        ledger.beginAttempt(at: startedAt, epoch: rung)
        edges(&buffer, panel, startedAt)
        ledger.endAttempt()
        buffer.noteNativeTurnStarted(surfaceId: panel, at: startedAt)
        afterAcceptance(&buffer, panel, startedAt)
        let next = buffer.ringEpoch(surfaceId: panel)
        var input = MailboxDoorbell.Input(nativeRoute: true, epoch: next)
        input.rungThisEpoch = ledger.rung(in: next)
        input.recentAttempts = ledger.rings(at: startedAt)
        input.inFlight = ledger.inFlight
        return (rung, next, MailboxDoorbell.decide(input))
    }

    /// OpenCode's journal dropped the invitation turn's working edge; only its
    /// idle edge landed, before the acceptance. The next envelope rings.
    func testNativeAcceptanceOpensNextIdleWhenOnlyTheIdleEdgeLanded() {
        let result = nativeRingThenNextDecision(edges: { buffer, panel, startedAt in
            buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: startedAt.addingTimeInterval(0.17))
        })
        XCTAssertNotEqual(result.next, result.rung)
        XCTAssertEqual(result.decision, .ring)
    }

    /// The acceptance landed before the idle edge: the turn is working until
    /// that edge, and the edge opens a new idle period that rings.
    func testNativeAcceptanceBeforeIdleEdgeRingsAtThatEdge() {
        var working: String?
        let result = nativeRingThenNextDecision(edges: { _, _, _ in }, afterAcceptance: { buffer, panel, startedAt in
            working = buffer.ringEpoch(surfaceId: panel)
            XCTAssertEqual(buffer.agentTurn(surfaceId: panel)?.atPrompt, false)
            buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: startedAt.addingTimeInterval(0.2))
        })
        XCTAssertNotEqual(working, result.rung)
        XCTAssertNotEqual(result.next, result.rung)
        XCTAssertEqual(result.decision, .ring)
    }

    /// Pi and omp report both edges directly: the acceptance changes nothing,
    /// and a second ring inside the new idle period is still refused.
    func testNativeAcceptanceKeepsSeenEdgesAndOncePerIdle() {
        var buffer = MailboxStdinBuffer()
        var ledger = MailboxDoorbell.Ledger()
        let panel = UUID(), idleAt = Date(timeIntervalSince1970: 1_000)
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: idleAt)
        let startedAt = idleAt.addingTimeInterval(40)
        ledger.beginAttempt(at: startedAt, epoch: buffer.ringEpoch(surfaceId: panel))
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: startedAt.addingTimeInterval(0.05))
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: startedAt.addingTimeInterval(0.1))
        ledger.endAttempt()
        let afterEdges = buffer.ringEpoch(surfaceId: panel)
        buffer.noteNativeTurnStarted(surfaceId: panel, at: startedAt)
        XCTAssertEqual(buffer.ringEpoch(surfaceId: panel), afterEdges)

        // Second envelope rings in the new idle period; a third in that same period does not.
        ledger.beginAttempt(at: startedAt.addingTimeInterval(1), epoch: afterEdges)
        ledger.endAttempt()
        var input = MailboxDoorbell.Input(nativeRoute: true, epoch: afterEdges)
        input.rungThisEpoch = ledger.rung(in: buffer.ringEpoch(surfaceId: panel))
        XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "once_per_idle"))

        // The typed route's once-per-idle rule is untouched too.
        input.nativeRoute = false
        XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "once_per_idle"))
    }

    func testAlreadyAdmittedReplayRearmsIdleEpochForLaterMail() {
        let registrationID = UUID()
        let epoch = "idle"
        var ledger = MailboxDoorbell.Ledger()
        ledger.beginAttempt(at: Date(timeIntervalSince1970: 1), epoch: epoch)
        var nativeCovered: Set<String> = []

        XCTAssertTrue(MailboxNativeDoorbell.recordAcceptance(["mail-a"],
            registrationID: registrationID, currentRegistrationID: registrationID,
            nativeCovered: &nativeCovered, ledger: &ledger, rearmEpoch: epoch))
        XCTAssertEqual(nativeCovered, ["mail-a"])
        XCTAssertEqual(ledger.coveredIds, ["mail-a"])
        XCTAssertNil(ledger.rungEpoch)

        var input = MailboxDoorbell.Input(nativeRoute: true, epoch: epoch)
        input.hasUnread = true
        input.unreadIds = ["mail-a", "mail-b"]
        input.coveredIds = ledger.coveredIds
        input.rungThisEpoch = ledger.rung(in: epoch)
        XCTAssertEqual(MailboxDoorbell.decide(input), .ring,
            "the replay covers A but must not strand uncovered B in the same idle period")
    }

    private func nativeProcess(_ parent: pid_t, start: UInt64, tty: dev_t = -1) -> MailboxAgentForeground.ProcessTerminalInfo {
        .init(processGroup: 10, terminalForegroundGroup: 10, terminalDevice: tty,
              isZombie: false, startTime: start, parentPID: parent)
    }

    func testNativeSubscriberAcceptsDetachedDescendantWithoutTTY() {
        let processes: [pid_t: MailboxAgentForeground.ProcessTerminalInfo] = [
            10: nativeProcess(1, start: 100, tty: 7),
            20: nativeProcess(10, start: 200),
            30: nativeProcess(20, start: 300)
        ]
        // The kernel peer is the no-TTY hook's child; agent_pid names its
        // foreground harness. The direct in-process Pi listener also works.
        for (pid, start): (pid_t, UInt64) in [(30, 300), (10, 100)] {
            XCTAssertEqual(MailboxNativeDoorbell.verifiedAgent(peer: .init(pid: pid, startTime: start),
                agentPID: 10, readProcess: { processes[$0] }), processes[10])
        }
    }

    func testNativeSubscriberRejectsUnrelatedCallerEvenOnSameTTY() {
        let processes: [pid_t: MailboxAgentForeground.ProcessTerminalInfo] = [
            10: nativeProcess(1, start: 100, tty: 7),
            20: nativeProcess(1, start: 200, tty: 7)
        ]
        XCTAssertNil(MailboxNativeDoorbell.verifiedAgent(peer: .init(pid: 20, startTime: 200),
            agentPID: 10, readProcess: { processes[$0] }))
        XCTAssertNil(MailboxNativeDoorbell.verifiedAgent(peer: nil,
            agentPID: 10, readProcess: { processes[$0] }))
    }

    func testNativeSubscriberRejectsReusedProcessIdentities() {
        let processes: [pid_t: MailboxAgentForeground.ProcessTerminalInfo] = [
            10: nativeProcess(1, start: 100, tty: 7),
            20: nativeProcess(10, start: 200),
            30: nativeProcess(20, start: 300)
        ]
        let peer = MailboxStdinBuffer.AgentProcess(pid: 30, startTime: 300)
        XCTAssertNil(MailboxNativeDoorbell.verifiedAgent(peer: .init(pid: 30, startTime: 299),
            agentPID: 10, readProcess: { processes[$0] }), "peer replaced since socket acceptance")
        var replacedParent = processes
        replacedParent[20] = nativeProcess(10, start: 400)
        XCTAssertNil(MailboxNativeDoorbell.verifiedAgent(peer: peer, agentPID: 10,
            readProcess: { replacedParent[$0] }), "replacement parent cannot be younger than child")
        for changedPID: pid_t in [10, 20, 30] {
            var reads: [pid_t: Int] = [:]
            XCTAssertNil(MailboxNativeDoorbell.verifiedAgent(peer: peer, agentPID: 10, readProcess: { pid in
                reads[pid, default: 0] += 1
                guard var info = processes[pid] else { return nil }
                if pid == changedPID && reads[pid, default: 0] > 1 { info.startTime += 1 }
                return info
            }), "PID \(changedPID) changed identity during ancestry walk")
        }
    }

    func testOpenCodeClaimRequiresTheForegroundTUIProcessGroupLeader() {
        func process(group: pid_t, foreground: pid_t, tty: dev_t, start: UInt64, parent: pid_t) -> MailboxAgentForeground.ProcessTerminalInfo {
            .init(processGroup: group, terminalForegroundGroup: foreground, terminalDevice: tty,
                  isZombie: false, startTime: start, parentPID: parent)
        }
        let trusted: [pid_t: MailboxAgentForeground.ProcessTerminalInfo] = [
            100: process(group: 100, foreground: 100, tty: 7, start: 100, parent: 1),
            110: process(group: 100, foreground: 100, tty: 7, start: 200, parent: 100),
        ]
        XCTAssertTrue(MailboxNativeDoorbell.verifiedOpenCodeTUIClaim(
            peerPID: 110, claimedTuiPID: 100, peerTTYDevice: 7, panelTTYDevice: 7,
            readProcess: { trusted[$0] }
        ), "the wrapper's c11 CLI child may claim its foreground TUI parent on the target panel")

        XCTAssertFalse(MailboxNativeDoorbell.verifiedOpenCodeTUIClaim(
            peerPID: 110, claimedTuiPID: 110, peerTTYDevice: 7, panelTTYDevice: 7,
            readProcess: { trusted[$0] }
        ), "a child cannot claim itself as the displayed TUI")
        XCTAssertFalse(MailboxNativeDoorbell.verifiedOpenCodeTUIClaim(
            peerPID: 110, claimedTuiPID: 100, peerTTYDevice: 8, panelTTYDevice: 7,
            readProcess: { trusted[$0] }
        ), "claim socket must come from the TUI's own terminal")
        XCTAssertFalse(MailboxNativeDoorbell.verifiedOpenCodeTUIClaim(
            peerPID: 110, claimedTuiPID: 100, peerTTYDevice: 7, panelTTYDevice: 8,
            readProcess: { trusted[$0] }
        ), "a TUI cannot claim a different panel's terminal")
        XCTAssertFalse(MailboxNativeDoorbell.verifiedOpenCodeTUIClaim(
            peerPID: 110, claimedTuiPID: 100, peerTTYDevice: 7, panelTTYDevice: nil,
            readProcess: { trusted[$0] }
        ), "an unknown target panel terminal fails closed")
        XCTAssertFalse(MailboxNativeDoorbell.verifiedOpenCodeTUIClaim(
            peerPID: 110, claimedTuiPID: 100, peerTTYDevice: nil, panelTTYDevice: 7,
            readProcess: { trusted[$0] }
        ), "unreadable peer terminal identity fails closed")
    }

    private func registration(panel: UUID = UUID(), pid: pid_t = 123, start: UInt64 = 456,
                              route: MailboxNativeDoorbell.Route = .piExtension) -> MailboxNativeDoorbell.Registration {
        .init(id: UUID(), panelID: panel, agentPID: pid, processStart: start,
              sessionID: UUID().uuidString, route: route, canQueue: false)
    }

    func testNativeDeliveryUsesCommonGuardsWithoutReadingDraft() {
        let panel = UUID()
        let state = MailboxStdinBufferStore()
        state.buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: Date())
        let entry = MailboxStdinBuffer.Entry(id: "mail", recipientName: "pi", block: "body", bufferedAt: Date())
        var captures = 0
        let gate = MailboxStdinDelivery.Gate(nativeRoute: true, ownsTerminal: true, inputTransactionActive: true)
        let result = MailboxStdinDelivery.deliver(state: state, surfaceId: panel, entry: entry, gate: gate,
            logEvicted: { _ in }, ringInput: { capture in
                if capture { captures += 1 }
                return MailboxDoorbell.Input(nativeRoute: true, focused: true, operatorKeyAge: 0, textBoxUnsent: true, prompt: nil)
            })
        XCTAssertEqual(result, .doorbell(bytes: 4, effect: .ring))
        XCTAssertEqual(captures, 0)
        let stranded = MailboxDoorbell.Input(nativeRoute: true, rungThisEpoch: true, prompt: nil, strandedPending: true)
        XCTAssertFalse(MailboxDoorbellSequence.needsStrandedLook(stranded))
        XCTAssertFalse(MailboxDoorbellSequence.submitsStranded(stranded, composer: .matches))
        var input = MailboxDoorbell.Input(nativeRoute: true, prompt: nil)
        input.optedOut = true; XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "opted_out"))
        input.optedOut = false; input.stdinDelivery = false; XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "not_stdin"))
        input.stdinDelivery = true; input.recentAttempts = MailboxDoorbell.rateCap
        XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "rate_capped"))
        input.recentAttempts = 0; input.unreadIds = ["mail"]; input.coveredIds = ["mail"]
        XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "already_covered"))
    }

    func testIdleOnlyNativeWaitsThroughTurnAndThenRingsWithoutCapture() {
        let panel = UUID(), state = MailboxStdinBufferStore()
        state.buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: Date())
        let entry = MailboxStdinBuffer.Entry(id: "mail", recipientName: "pi", block: "body", bufferedAt: Date())
        var reads = 0
        let input: (Bool) -> MailboxDoorbell.Input = { capture in
            if capture { reads += 1 }; return .init(nativeRoute: true, prompt: nil)
        }
        let busy = MailboxStdinDelivery.Gate(nativeRoute: true, ownsTerminal: true, journalTurnOpen: true)
        XCTAssertEqual(MailboxStdinDelivery.deliver(state: state, surfaceId: panel, entry: entry, gate: busy,
            logEvicted: { _ in }, ringInput: input), .buffered(bytes: 4))
        state.buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: Date().addingTimeInterval(1))
        XCTAssertEqual(MailboxStdinDelivery.deliver(state: state, surfaceId: panel, entry: entry,
            gate: .init(nativeRoute: true, ownsTerminal: true), logEvicted: { _ in }, ringInput: input), .doorbell(bytes: 4, effect: .ring))
        XCTAssertEqual(reads, 0)
    }

    func testTimeoutFallsThroughTypedTurnGateAndLateAcceptanceIsReportedOnce() {
        let broker = MailboxNativeDoorbell(), reg = registration()
        let dispatched = expectation(description: "native dispatched")
        let failed = expectation(description: "timeout enters typed gate")
        let accepted = expectation(description: "late acceptance")
        let state = MailboxStdinBufferStore()
        state.buffer.noteAgentTurn(surfaceId: reg.panelID, atPrompt: false, at: Date())
        broker.register(reg, write: { frame in
            XCTAssertEqual(frame["text"] as? String, MailboxDoorbell.text)
            dispatched.fulfill(); return true
        }, close: {})
        let request = broker.deliver(reg, timeout: 0.03) { result in
            switch result {
            case .failed(let reason):
                XCTAssertEqual(reason, "native_timeout")
                // Native acceptance already started a turn, but its ack is late.
                // The production typed admission path must buffer without capture.
                let entry = MailboxStdinBuffer.Entry(id: "mail", recipientName: "pi", block: "body", bufferedAt: Date())
                let outcome = MailboxStdinDelivery.deliver(state: state, surfaceId: reg.panelID, entry: entry,
                    gate: .init(ownsTerminal: true, journalTurnOpen: true), logEvicted: { _ in },
                    ringInput: { _ in XCTFail("typed fallback read a running turn"); return .init() })
                XCTAssertEqual(outcome, .buffered(bytes: 4)); failed.fulfill()
            case .accepted(let late): XCTAssertTrue(late); accepted.fulfill()
            case .alreadyAdmitted: XCTFail("timeout attempt cannot replay as already admitted")
            case .queued: XCTFail("this route has no inline mail to queue")
            }
        }
        wait(for: [dispatched, failed], timeout: 10)
        broker.resolve(reg, requestID: request, result: .accepted(late: false))
        broker.resolve(reg, requestID: request, result: .accepted(late: false))
        wait(for: [accepted], timeout: 10)
        broker.disconnect(reg)
    }

    /// Each consumer reason the log names is distinct from a timeout; unknown
    /// or absent reasons stay `native_rejected`.
    func testConsumerRejectionReasonsNameTheNativeFailure() throws {
        let cases: [(String?, String)] = [
            ("transcript_unavailable", "native_transcript_unavailable"),
            ("inbox_unavailable", "native_inbox_unavailable"),
            ("inbox_write_failed", "native_inbox_write_failed"),
            ("unconfirmed", "native_unconfirmed"),
            ("unsupported_invitation", "native_unsupported_invitation"),
            ("session_conflict", "native_session_conflict"),
            (nil, "native_rejected"),
            ("anything else", "native_rejected"),
        ]
        for (reason, expected) in cases {
            let broker = MailboxNativeDoorbell(), reg = registration()
            let offered = offerNatively(broker, reg)
            let failed = expectation(description: expected)
            offered.reply = { result in XCTAssertEqual(result, .failed(expected)); failed.fulfill() }
            var frame: [String: Any] = ["type": "rejected", "delivery_id": try offered.deliveryID()]
            if let reason { frame["reason"] = reason }
            broker.consume(try JSONSerialization.data(withJSONObject: frame), registration: reg)
            wait(for: [failed], timeout: 10)
            broker.disconnect(reg)
        }
    }

    func testExplicitRefusalIsNamedOnlyForClaude() throws {
        let routes: [MailboxNativeDoorbell.Route] = [.claudeInbox, .piExtension, .ompExtension, .opencodePlugin]
        for route in routes {
            let broker = MailboxNativeDoorbell(), reg = registration(route: route)
            let offered = offerNatively(broker, reg)
            let expected = route == .claudeInbox ? "native_refused" : "native_rejected"
            let failed = expectation(description: route.rawValue)
            offered.reply = { result in XCTAssertEqual(result, .failed(expected)); failed.fulfill() }
            broker.consume(try JSONSerialization.data(withJSONObject: [
                "type": "rejected", "delivery_id": try offered.deliveryID(), "reason": "refused",
            ]), registration: reg)
            wait(for: [failed], timeout: 10)
            broker.disconnect(reg)
        }
    }

    func testAcceptanceAfterNamedRejectionIsLate() throws {
        let broker = MailboxNativeDoorbell(), reg = registration()
        let offered = offerNatively(broker, reg)
        let failed = expectation(description: "unconfirmed"), accepted = expectation(description: "late")
        offered.reply = { result in
            if result == .failed("native_unconfirmed") { failed.fulfill() }
            if result == .accepted(late: true) { accepted.fulfill() }
        }
        let id = try offered.deliveryID()
        broker.consume(try JSONSerialization.data(withJSONObject: ["type": "rejected", "delivery_id": id, "reason": "unconfirmed"]), registration: reg)
        wait(for: [failed], timeout: 10)
        broker.consume(try JSONSerialization.data(withJSONObject: ["type": "accepted", "delivery_id": id]), registration: reg)
        wait(for: [accepted], timeout: 10)
        broker.disconnect(reg)
    }

    private final class NativeOffer {
        private let lock = NSLock()
        private var id: String?
        private var handler: ((MailboxNativeDoorbell.Result) -> Void)?
        let sent: XCTestExpectation
        init(_ sent: XCTestExpectation) { self.sent = sent }
        func record(_ value: String?) { lock.lock(); id = value; lock.unlock(); sent.fulfill() }
        func deliveryID() throws -> String { lock.lock(); defer { lock.unlock() }; return try XCTUnwrap(id) }
        var reply: ((MailboxNativeDoorbell.Result) -> Void)? {
            get { lock.lock(); defer { lock.unlock() }; return handler }
            set { lock.lock(); handler = newValue; lock.unlock() }
        }
    }

    /// Registers a listener, offers once with a long deadline, and waits for the
    /// deliver frame so its delivery ID is known.
    private func offerNatively(_ broker: MailboxNativeDoorbell, _ reg: MailboxNativeDoorbell.Registration) -> NativeOffer {
        let offer = NativeOffer(expectation(description: "deliver frame"))
        broker.register(reg, write: { frame in
            if frame["type"] as? String == "deliver" { offer.record(frame["delivery_id"] as? String) }
            return true
        }, close: {})
        broker.deliver(reg, timeout: 30) { result in offer.reply?(result) }
        wait(for: [offer.sent], timeout: 10)
        return offer
    }

    func testDeadlineDoesNotWaitForAnotherPanelSocketWrite() {
        let broker = MailboxNativeDoorbell(), first = registration(), second = registration()
        let writing = expectation(description: "first socket blocked")
        let deadline = expectation(description: "second deadline is independent of writer")
        let release = DispatchSemaphore(value: 0)
        broker.register(first, write: { _ in
            // Held past the 10 s wait below, so a deadline that waited on this write fails.
            writing.fulfill(); _ = release.wait(timeout: .now() + 30); return true
        }, close: {})
        broker.register(second, write: { _ in true }, close: {})
        broker.deliver(first, timeout: 5) { _ in }
        wait(for: [writing], timeout: 10)
        broker.deliver(second, timeout: 0.03) { result in
            XCTAssertEqual(result, .failed("native_timeout")); deadline.fulfill()
        }
        wait(for: [deadline], timeout: 10)
        release.signal()
        broker.disconnect(first)
        broker.disconnect(second)
    }

    func testReplacementRejectsOldInFlightAndOldDisconnectCannotRemoveNewSession() {
        let broker = MailboxNativeDoorbell(), old = registration()
        let sent = expectation(description: "old sent"), failed = expectation(description: "old failed")
        broker.register(old, write: { frame in
            if frame["type"] as? String == "deliver" { sent.fulfill() }
            return true
        }, close: {})
        let request = broker.deliver(old) { result in XCTAssertEqual(result, .failed("native_replaced")); failed.fulfill() }
        wait(for: [sent], timeout: 10)
        let next = registration(panel: old.panelID)
        broker.register(next, write: { _ in true }, close: {})
        broker.disconnect(old)
        broker.resolve(old, requestID: request, result: .accepted(late: false))
        XCTAssertEqual(broker.registration(panelID: old.panelID), next)
        wait(for: [failed], timeout: 10)
        broker.disconnect(next)
    }

    func testProcessIdentityRejectsPIDReuseAndOtherHarness() {
        let reg = registration()
        XCTAssertTrue(reg.matches(process: .init(pid: 123, startTime: 456), kind: "pi"))
        XCTAssertFalse(reg.matches(process: .init(pid: 123, startTime: 457), kind: "pi"))
        XCTAssertFalse(reg.matches(process: .init(pid: 124, startTime: 456), kind: "pi"))
        XCTAssertFalse(reg.matches(process: .init(pid: 123, startTime: 456), kind: "codex"))
        XCTAssertFalse(reg.matches(process: nil, kind: "pi"))
    }

    func testOmpRouteBindsOnlyToOmpAndHasAWireName() {
        let omp = MailboxNativeDoorbell.Registration(id: UUID(), panelID: UUID(), agentPID: 123, processStart: 456,
            sessionID: UUID().uuidString, route: .ompExtension, canQueue: false)
        XCTAssertEqual(MailboxNativeDoorbell.Route(rawValue: "omp_extension"), .ompExtension)
        XCTAssertTrue(omp.matches(process: .init(pid: 123, startTime: 456), kind: "omp"))
        // A Pi panel never accepts an omp stream, nor the reverse.
        XCTAssertFalse(omp.matches(process: .init(pid: 123, startTime: 456), kind: "pi"))
        XCTAssertFalse(registration().matches(process: .init(pid: 123, startTime: 456), kind: "omp"))
        XCTAssertFalse(omp.matches(process: .init(pid: 123, startTime: 457), kind: "omp"))
    }

    func testDshRouteBindsOnlyToDshAndHandsARefusalToTheTypedDoorbell() {
        XCTAssertEqual(MailboxNativeDoorbell.Route(rawValue: "dsh_plugin"), .dshPlugin)
        let dsh = registration(route: .dshPlugin)
        let process = MailboxStdinBuffer.AgentProcess(pid: dsh.agentPID, startTime: dsh.processStart)
        XCTAssertTrue(dsh.matches(process: process, kind: "dsh"))
        XCTAssertFalse(dsh.matches(process: process, kind: "pi"))
        XCTAssertFalse(registration().matches(process: process, kind: "dsh"))
        // dsh's console has a composer reader, and the plugin takes its prompt
        // back before it refuses, so the same mail goes to the typed doorbell.
        XCTAssertTrue(PromptInputClassifier.supportsComposer(harness: "dsh"))
        XCTAssertTrue(MailboxNativeDoorbell.failureSticksToTypedGate(route: .dshPlugin, reason: "native_rejected"))
        let failed = MailboxNativeDoorbell.Fallback(registration: dsh, ids: ["a"], reason: "native_rejected")
        XCTAssertTrue(failed.blocksNative(registrationID: dsh.id, unreadIDs: ["a"], coveredIDs: []))
        XCTAssertFalse(failed.blocksTyped(unreadIDs: ["a"], coveredIDs: []))
        XCTAssertFalse(failed.blocksNative(registrationID: UUID(), unreadIDs: ["a"], coveredIDs: []), "a restarted plugin tries native again")
    }

    func testOmpRejectedBusyDoesNotStickFallback() {
        // omp has no typed composer reader: a busy reject (before any side
        // effect) must try native again at the next ring.
        XCTAssertFalse(MailboxNativeDoorbell.failureSticksToTypedGate(route: .ompExtension, reason: "native_rejected"))
        // Pi has a typed reader, so its busy reject is the seam's typed handoff.
        XCTAssertTrue(MailboxNativeDoorbell.failureSticksToTypedGate(route: .piExtension, reason: "native_rejected"))
        // A timeout may follow a turn that already started; it still sticks.
        for reason in ["native_timeout", "native_unavailable", "native_disconnected", "native_replaced", "native_write_failed"] {
            XCTAssertTrue(MailboxNativeDoorbell.failureSticksToTypedGate(route: .ompExtension, reason: reason), reason)
        }
        XCTAssertTrue(MailboxNativeDoorbell.failureSticksToTypedGate(route: .claudeInbox, reason: "native_rejected"))
    }

    func testOmpHardFailureAdmitsNewMailWithoutRetryingTheSameFailedIDs() {
        let broker = MailboxNativeDoorbell(), reg = registration(route: .ompExtension)
        let state = MailboxStdinBufferStore()
        state.buffer.noteAgentTurn(surfaceId: reg.panelID, atPrompt: true, at: Date())
        var fallback: MailboxNativeDoorbell.Fallback?
        var nativeCovered: Set<String> = []
        let sent = [expectation(description: "first native invitation"), expectation(description: "new mail invitation")]
        var writes = 0
        broker.register(reg, write: { frame in
            XCTAssertEqual(frame["text"] as? String, MailboxDoorbell.text)
            if writes < sent.count { sent[writes].fulfill() }
            writes += 1
            return true
        }, close: {})
        defer { broker.disconnect(reg) }

        func nativeAvailable(arrivingID: String? = nil) -> Bool {
            let unread = Set(state.buffer.queuedEntries(surfaceId: reg.panelID).map(\.id))
            return fallback?.blocksNative(registrationID: reg.id, unreadIDs: unread,
                coveredIDs: state.doorbell.ledger(for: reg.panelID).coveredIds, arrivingID: arrivingID) != true
        }
        func admit(_ id: String) -> MailboxStdinDelivery.AdmitResult {
            // Workspace reads the admission gate before enqueue. An active
            // input transaction must not hide newly available native delivery.
            let gate = MailboxStdinDelivery.Gate(nativeRoute: nativeAvailable(arrivingID: id),
                ownsTerminal: true, inputTransactionActive: true)
            return MailboxStdinDelivery.deliver(state: state, surfaceId: reg.panelID,
                entry: .init(id: id, recipientName: "omp", block: "body", bufferedAt: Date()), gate: gate,
                logEvicted: { _ in }, ringInput: { capture in
                    XCTAssertFalse(capture, "omp must not fall through to a composer reader")
                    return .init(nativeRoute: nativeAvailable(), prompt: nil)
                })
        }
        func offer(_ ids: Set<String>) -> UUID {
            broker.deliver(reg, timeout: 30) { result in
                switch result {
                case .failed(let reason):
                    fallback = .init(registration: reg, ids: ids, reason: reason)
                case .accepted(let late):
                    XCTAssertTrue(late)
                    state.doorbell.update(surfaceId: reg.panelID) { ledger in
                        _ = MailboxNativeDoorbell.recordAcceptance(ids, registrationID: reg.id,
                            currentRegistrationID: broker.registration(panelID: reg.panelID)?.id,
                            nativeCovered: &nativeCovered, ledger: &ledger)
                    }
                case .alreadyAdmitted:
                    XCTFail("this test does not send a replayed acceptance")
                case .queued:
                    XCTFail("this test does not queue inline mail")
                }
            }
        }

        XCTAssertEqual(admit("first"), .doorbell(bytes: 4, effect: .ring))
        let first = offer(["first"])
        wait(for: [sent[0]], timeout: 10)
        broker.resolve(reg, requestID: first, result: .failed("native_timeout"))
        XCTAssertFalse(nativeAvailable(), "rechecks must not retry the failed envelope")
        XCTAssertEqual(admit("first"), .buffered(bytes: 4), "redelivery of one ID is not new mail")

        XCTAssertEqual(admit("second"), .doorbell(bytes: 4, effect: .ring))
        let second = offer(["first", "second"])
        wait(for: [sent[1]], timeout: 10)
        broker.resolve(reg, requestID: second, result: .failed("native_write_failed"))
        XCTAssertFalse(nativeAvailable(), "a failed retry must latch its new IDs too")
        XCTAssertEqual(admit("second"), .buffered(bytes: 4))

        broker.resolve(reg, requestID: first, result: .accepted(late: false))
        XCTAssertEqual(nativeCovered, ["first"], "late acceptance covers only dispatch-time IDs")
        XCTAssertFalse(nativeAvailable(), "late acceptance must not clear the newer failure")
        XCTAssertEqual(admit("third"), .doorbell(bytes: 4, effect: .ring))
    }

    func testNativeFallbackPreservesTypedRoutesAndIgnoresCoveredNewMail() {
        for route: MailboxNativeDoorbell.Route in [.ompExtension, .piExtension, .claudeInbox] {
            let reg = registration(route: route)
            let fallback = MailboxNativeDoorbell.Fallback(registration: reg, ids: ["failed"], reason: "native_timeout")
            XCTAssertTrue(fallback.blocksNative(registrationID: reg.id, unreadIDs: ["failed"], coveredIDs: []))
            XCTAssertEqual(fallback.blocksNative(registrationID: reg.id, unreadIDs: ["failed", "new"], coveredIDs: []),
                           route != .ompExtension)
            XCTAssertEqual(fallback.blocksNative(registrationID: reg.id, unreadIDs: ["failed"], coveredIDs: [], arrivingID: "new"),
                           route != .ompExtension, "arrival is visible before enqueue")
            XCTAssertTrue(fallback.blocksNative(registrationID: reg.id, unreadIDs: ["failed", "new"], coveredIDs: ["new"]))
            XCTAssertTrue(fallback.blocksNative(registrationID: reg.id, unreadIDs: ["failed"], coveredIDs: ["new"], arrivingID: "new"))
            XCTAssertFalse(fallback.blocksNative(registrationID: reg.id, unreadIDs: ["failed"], coveredIDs: ["failed"]))
            XCTAssertFalse(fallback.blocksNative(registrationID: UUID(), unreadIDs: ["failed"], coveredIDs: []))
        }
    }

    func testOpenCodeDisplayedRouteConflictHoldsTypedDelivery() {
        let reg = MailboxNativeDoorbell.Registration(id: UUID(), panelID: UUID(), agentPID: 123,
            processStart: 456, sessionID: UUID().uuidString, route: .opencodePlugin,
            canQueue: false, supportsAttemptReplay: true)
        let conflict = MailboxNativeDoorbell.Fallback(
            registration: reg, ids: ["mail-a"], reason: "native_session_conflict"
        )
        XCTAssertTrue(conflict.blocksTyped(unreadIDs: ["mail-a"], coveredIDs: []))
        XCTAssertFalse(conflict.blocksTyped(unreadIDs: ["mail-b"], coveredIDs: []))
        XCTAssertFalse(conflict.blocksTyped(unreadIDs: ["mail-a"], coveredIDs: ["mail-a"]))

        let ordinaryFailure = MailboxNativeDoorbell.Fallback(
            registration: reg, ids: ["mail-a"], reason: "native_timeout"
        )
        XCTAssertTrue(ordinaryFailure.blocksTyped(unreadIDs: ["mail-a"], coveredIDs: []),
                      "an ambiguous prompt result must be retried natively with the same attempt ID")
        XCTAssertFalse(ordinaryFailure.blocksTyped(unreadIDs: ["mail-b"], coveredIDs: []),
                       "the ambiguous attempt does not hide later mail")

        let notReady = MailboxNativeDoorbell.Fallback(
            registration: reg, ids: ["mail-a"], reason: "native_not_ready"
        )
        XCTAssertTrue(notReady.blocksTyped(unreadIDs: ["mail-a"], coveredIDs: []),
                      "busy OpenCode mail must stay buffered until native delivery can resume")
        XCTAssertFalse(notReady.blocksTyped(unreadIDs: ["mail-a"], coveredIDs: ["mail-a"]))
        XCTAssertTrue(MailboxNativeDoorbell.namedRejections.contains("not_ready"))

        let otherRoute = MailboxNativeDoorbell.Fallback(
            registration: registration(route: .piExtension), ids: ["mail-a"], reason: "native_not_ready"
        )
        XCTAssertFalse(otherRoute.blocksTyped(unreadIDs: ["mail-a"], coveredIDs: []),
                       "OpenCode readiness policy must not leak into other consumers")
    }

    func testNativeAndFallbackLogsNameTheirRoutes() throws {
        let line = MailboxDispatchLog.serialize(event: .handler(id: "mail", recipient: "pi", handler: "stdin", outcome: .doorbell,
            bytes: 5, elapsedMs: nil, reason: "submitted", route: "typed", nativeRoute: "pi_extension", nativeFailure: "native_timeout"), at: Date())
        let data = try XCTUnwrap(line.data(using: .utf8))
        let event = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(event["route"] as? String, "typed")
        XCTAssertEqual(event["native_route"] as? String, "pi_extension")
        XCTAssertEqual(event["native_failure"] as? String, "native_timeout")
    }
}

/// Exact SessionStart bridge captures run in the host-free logic target.
final class ClaudeBridgeConversationTests: XCTestCase {
    func testClaudeBridgeCapturesExactOfflineSessionWithoutCwdAndPreservesIdentityOnReconnect() async throws {
        let store = ConversationStore(), panel = UUID().uuidString, session = UUID().uuidString
        let first = await store.captureClaudeBridgeSession(surfaceId: panel, sessionID: session, isCurrent: { true })
        XCTAssertEqual(first?.id, session)
        XCTAssertEqual(first?.kind, "claude-code")
        XCTAssertEqual(first?.capturedVia, .hook)
        XCTAssertEqual(first?.isEligibleCausalOwner, true)
        XCTAssertNil(first?.cwd)
        let again = await store.captureClaudeBridgeSession(surfaceId: panel, sessionID: session, isCurrent: { true })
        XCTAssertEqual(again?.capturedAt, first?.capturedAt, "reconnect does not manufacture a lifecycle clock")
        let snapshot = await store.conversations(for: panel)
        XCTAssertTrue(snapshot.history.isEmpty)
    }

    func testClaudeBridgeRejectsDelayedOrMalformedCaptureAndAllowsRealClear() async {
        let store = ConversationStore(), panel = UUID().uuidString
        let firstSession = UUID().uuidString, nextSession = UUID().uuidString
        _ = await store.captureClaudeBridgeSession(surfaceId: panel, sessionID: firstSession, isCurrent: { true })
        _ = await store.captureClaudeBridgeSession(surfaceId: panel, sessionID: nextSession, isCurrent: { true })
        let delayed = await store.captureClaudeBridgeSession(surfaceId: panel, sessionID: firstSession, isCurrent: { false })
        XCTAssertNil(delayed)
        let malformed = await store.captureClaudeBridgeSession(surfaceId: panel, sessionID: "invalid", isCurrent: { true })
        XCTAssertNil(malformed)
        let malformedPanel = await store.captureClaudeBridgeSession(surfaceId: "invalid", sessionID: firstSession, isCurrent: { true })
        XCTAssertNil(malformedPanel)
        let owner = await store.active(for: panel)
        XCTAssertEqual(owner?.id, nextSession, "a delayed SessionStart cannot restore the pre-/clear owner")
    }

    func testClaudeBridgeConflictingCausalOwnersStayQuarantined() async {
        let store = ConversationStore(), firstPanel = UUID().uuidString, secondPanel = UUID().uuidString
        let session = UUID().uuidString
        _ = await store.captureClaudeBridgeSession(surfaceId: firstPanel, sessionID: session, isCurrent: { true })
        _ = await store.captureClaudeBridgeSession(surfaceId: secondPanel, sessionID: session, isCurrent: { true })
        let first = await store.active(for: firstPanel), second = await store.active(for: secondPanel)
        XCTAssertEqual(first?.quarantineReason, .conflictingCausalIdentity)
        XCTAssertEqual(second?.quarantineReason, .conflictingCausalIdentity)
    }
}

/// C11-555: a harness that never reports a turn edge keeps one idle period
/// for its whole session. Once-per-idle holds there only for
/// `turnlessReringInterval` after the last ring; then mail no ring covered
/// may ring again, and every other hold still wins.
final class TurnlessReringTests: XCTestCase {

    private let interval = MailboxDoorbell.turnlessReringInterval

    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    /// The live case: one ring at attach, the ring's Return, then new mail.
    /// The epoch never moves, so the new mail would hold forever.
    private func turnlessPanelRungOnce() -> (MailboxStdinBufferStore, UUID, String) {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        state.buffer.noteAgentProcess(surfaceId: surface, process: .init(pid: 4242, startTime: 7))
        state.buffer.noteAgentAttached(surfaceId: surface, at: at(10))
        let epoch = state.buffer.ringEpoch(surfaceId: surface)
        state.doorbell.update(surfaceId: surface) { ledger in
            ledger.beginAttempt(at: self.at(20), epoch: epoch)
            ledger.endAttempt()
            MailboxDoorbellSequence.coverAfterSubmit(ledger: &ledger, unread: ["a"])
        }
        state.buffer.noteSubmit(surfaceId: surface, at: at(21))
        return (state, surface, epoch)
    }

    private func input(
        state: MailboxStdinBufferStore,
        surface: UUID,
        now: Date,
        unread: Set<String> = ["a", "b"]
    ) -> MailboxDoorbell.Input {
        let epoch = state.buffer.ringEpoch(surfaceId: surface)
        let ledger = state.doorbell.ledger(for: surface)
        let reringAt = MailboxDoorbellSequence.turnlessReringAt(ledger: ledger, epoch: epoch)
        var input = MailboxDoorbell.Input()
        input.rungThisEpoch = ledger.rung(in: epoch)
        input.turnlessReringDue = MailboxDoorbellSequence.turnlessReringDue(at: reringAt, now: now)
        input.recentAttempts = ledger.rings(at: now)
        input.unreadIds = unread
        input.coveredIds = ledger.coveredIds
        input.epoch = epoch
        input.now = now
        input.prompt = .empty
        return input
    }

    private func plan(
        _ input: MailboxDoorbell.Input,
        state: MailboxStdinBufferStore,
        surface: UUID
    ) -> MailboxDoorbellSequence.Plan {
        let ledger = state.doorbell.ledger(for: surface)
        return MailboxDoorbellSequence.plan(
            decision: MailboxDoorbell.decide(input),
            attempts: ledger.attempts,
            now: input.now,
            busyExhausted: false,
            strandedDoorbell: false,
            epoch: input.epoch,
            unreadIds: input.unreadIds,
            coveredIds: ledger.coveredIds,
            turnlessReringAt: MailboxDoorbellSequence.turnlessReringAt(ledger: ledger, epoch: input.epoch)
        )
    }

    func testRingReturnLeavesATurnlessPanelInTheSameEpoch() {
        let (state, surface, epoch) = turnlessPanelRungOnce()
        XCTAssertNil(state.buffer.agentTurn(surfaceId: surface))
        XCTAssertEqual(state.buffer.ringEpoch(surfaceId: surface), epoch)
        XCTAssertEqual(state.doorbell.ledger(for: surface).rungAt, at(20))
    }

    func testNewMailOnATurnlessPanelLooksAgainAndRingsAfterTheInterval() {
        let (state, surface, _) = turnlessPanelRungOnce()

        let early = input(state: state, surface: surface, now: at(100))
        XCTAssertEqual(MailboxDoorbell.decide(early), .skip(reason: "once_per_idle"))
        let held = plan(early, state: state, surface: surface)
        XCTAssertEqual(held.arrival, .keep(reason: "once_per_idle"))
        XCTAssertEqual(held.rearm, .after(20 + interval - 100), "looks again when the hold lifts")
        XCTAssertEqual(held.relook, "turnless_idle")

        let due = input(state: state, surface: surface, now: at(20 + interval))
        XCTAssertEqual(MailboxDoorbell.decide(due), .ring)
        var unreadPrompt = due
        unreadPrompt.prompt = nil
        XCTAssertTrue(MailboxDoorbell.needsPrompt(unreadPrompt), "a due re-ring still reads the screen")
    }

    func testDueReringStillYieldsToEveryOtherHold() {
        let (state, surface, _) = turnlessPanelRungOnce()
        let due = input(state: state, surface: surface, now: at(20 + interval))

        var draft = due
        draft.prompt = .draft
        XCTAssertEqual(MailboxDoorbell.decide(draft), .skip(reason: "draft"))
        var dialog = due
        dialog.prompt = .dialog
        XCTAssertEqual(MailboxDoorbell.decide(dialog), .skip(reason: "dialog"))
        var unreadable = due
        unreadable.prompt = nil
        XCTAssertEqual(MailboxDoorbell.decide(unreadable), .skip(reason: "unavailable"))
        var textBox = due
        textBox.textBoxUnsent = true
        XCTAssertEqual(MailboxDoorbell.decide(textBox), .skip(reason: "draft"))
        var typing = due
        typing.focused = true
        typing.operatorKeyAge = 1
        XCTAssertEqual(MailboxDoorbell.decide(typing), .deferRing(after: MailboxDoorbell.quietWindow - 1))
        var capped = due
        capped.recentAttempts = MailboxDoorbell.rateCap
        XCTAssertEqual(MailboxDoorbell.decide(capped), .skip(reason: "rate_capped"))
    }

    func testCoveredMailNeverReRings() {
        let (state, surface, _) = turnlessPanelRungOnce()

        let early = input(state: state, surface: surface, now: at(100), unread: ["a"])
        XCTAssertEqual(MailboxDoorbell.decide(early), .skip(reason: "once_per_idle"))
        XCTAssertEqual(plan(early, state: state, surface: surface).rearm, .none)

        let due = input(state: state, surface: surface, now: at(20 + interval * 4), unread: ["a"])
        XCTAssertEqual(MailboxDoorbell.decide(due), .skip(reason: "already_covered"))
        XCTAssertEqual(plan(due, state: state, surface: surface).rearm, .none)
    }

    func testAReRingStartsTheIntervalAgain() {
        let (state, surface, epoch) = turnlessPanelRungOnce()
        let second = at(20 + interval)
        state.doorbell.update(surfaceId: surface) { ledger in
            ledger.beginAttempt(at: second, epoch: epoch)
            ledger.endAttempt()
            MailboxDoorbellSequence.coverAfterSubmit(ledger: &ledger, unread: ["a", "b"])
        }
        let next = input(state: state, surface: surface, now: second.addingTimeInterval(60), unread: ["a", "b", "c"])
        XCTAssertEqual(MailboxDoorbell.decide(next), .skip(reason: "once_per_idle"))
        XCTAssertEqual(plan(next, state: state, surface: surface).rearm, .after(interval - 60))
    }

    /// C11H-163: a panel with turn edges whose idle period no edge closed
    /// after its ring (a Codex whose ring Return nothing recorded) gets the
    /// same re-ring as a panel with none.
    func testPanelWithNoEdgeSinceItsRingReRingsAfterTheInterval() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        state.buffer.noteAgentProcess(surfaceId: surface, process: .init(pid: 4242, startTime: 7))
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: true, at: at(10))
        let epoch = state.buffer.ringEpoch(surfaceId: surface)
        state.doorbell.update(surfaceId: surface) { ledger in
            ledger.beginAttempt(at: self.at(20), epoch: epoch)
            ledger.endAttempt()
            MailboxDoorbellSequence.coverAfterSubmit(ledger: &ledger, unread: ["a"])
        }
        // Codex's turn end while the clock already reads the prompt.
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: true, at: at(40))
        XCTAssertEqual(state.buffer.ringEpoch(surfaceId: surface), epoch)

        let early = input(state: state, surface: surface, now: at(100))
        XCTAssertEqual(MailboxDoorbell.decide(early), .skip(reason: "once_per_idle"))
        let held = plan(early, state: state, surface: surface)
        XCTAssertEqual(held.rearm, .after(20 + interval - 100), "looks again when the hold lifts")
        XCTAssertEqual(held.relook, "turnless_idle")

        let due = input(state: state, surface: surface, now: at(20 + interval))
        XCTAssertEqual(MailboxDoorbell.decide(due), .ring)
        let covered = input(state: state, surface: surface, now: at(20 + interval), unread: ["a"])
        XCTAssertEqual(MailboxDoorbell.decide(covered), .skip(reason: "already_covered"))
    }

    func testAnEdgeSinceTheRingEndsTheTurnlessWait() {
        let (state, surface, epoch) = turnlessPanelRungOnce()
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: false, at: at(30))
        XCTAssertNotEqual(state.buffer.ringEpoch(surfaceId: surface), epoch)
        XCTAssertNil(MailboxDoorbellSequence.turnlessReringAt(
            ledger: state.doorbell.ledger(for: surface),
            epoch: state.buffer.ringEpoch(surfaceId: surface)
        ), "a new period is not the rung one: nothing holds it once-per-idle")
    }

    func testTurnlessRecheckRowNamesTheMailItWaitsFor() {
        let entries = ["a", "b", "c"].map {
            MailboxStdinBuffer.Entry(id: $0, recipientName: "r", block: "", bufferedAt: at(1))
        }
        XCTAssertEqual(
            MailboxDoorbellSequence.relookEntry(entries, relook: "turnless_idle", coveredIds: ["a"])?.id,
            "b"
        )
        XCTAssertNil(MailboxDoorbellSequence.relookEntry(entries, relook: "turnless_idle", coveredIds: ["a", "b", "c"]))
        XCTAssertEqual(
            MailboxDoorbellSequence.relookEntry(entries, relook: "draft", coveredIds: ["a"])?.id,
            "a",
            "a held composer still names the oldest unread envelope"
        )
    }

    func testStrandedReturnStartsTheIntervalToo() {
        var ledger = MailboxDoorbell.Ledger()
        ledger.recordStrandedReturn(at: at(50), epoch: "10000|attach")
        XCTAssertEqual(
            MailboxDoorbellSequence.turnlessReringAt(ledger: ledger, epoch: "10000|attach"),
            at(50 + interval)
        )
        XCTAssertNil(MailboxDoorbellSequence.turnlessReringAt(ledger: ledger, epoch: "other|attach"))
    }
}

/// C11H-163: a local Codex rung through hc's input path. Codex reports only
/// turn ends, so the ring's Return is what starts the turn its turn end
/// closes; without it every later envelope held once-per-idle.
final class CodexRingIdlePeriodTests: XCTestCase {
    private func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }

    /// Attach, Codex's turn end at 10, one ring at 20 covering "a", its
    /// Return recorded by `route` at 21.
    private func codexRung(via route: MailboxStdinDelivery.RingReturn) -> (MailboxStdinBufferStore, UUID, String) {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        state.buffer.noteAgentProcess(surfaceId: surface, process: .init(pid: 4242, startTime: 7))
        state.buffer.noteAgentAttached(surfaceId: surface, at: at(1))
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: true, at: at(10))
        let epoch = state.buffer.ringEpoch(surfaceId: surface)
        state.doorbell.update(surfaceId: surface) { ledger in
            ledger.beginAttempt(at: self.at(20), epoch: epoch)
            ledger.endAttempt()
        }
        MailboxStdinDelivery.recordRingSubmitted(state: state, surfaceId: surface, unread: ["a"],
                                                 via: route, at: at(21))
        return (state, surface, epoch)
    }

    private func decide(_ state: MailboxStdinBufferStore, _ surface: UUID, unread: Set<String>,
                        now: Date) -> MailboxDoorbell.Decision {
        let epoch = state.buffer.ringEpoch(surfaceId: surface)
        let ledger = state.doorbell.ledger(for: surface)
        var input = MailboxDoorbell.Input()
        input.rungThisEpoch = ledger.rung(in: epoch)
        input.turnlessReringDue = MailboxDoorbellSequence.turnlessReringDue(
            at: MailboxDoorbellSequence.turnlessReringAt(ledger: ledger, epoch: epoch), now: now)
        input.recentAttempts = ledger.rings(at: now)
        input.unreadIds = unread
        input.coveredIds = ledger.coveredIds
        input.epoch = epoch
        input.now = now
        return MailboxDoorbell.decide(input)
    }

    private func gate(_ state: MailboxStdinBufferStore, _ surface: UUID, now: Date) -> MailboxStdinBuffer.PromptGate {
        state.buffer.promptGate(surfaceId: surface, isAgentKind: true, agentOwnsTerminal: true,
                                journalTurnOpen: false, now: now)
    }

    /// C11H-237: on another machine whose core says working, an unknown turn
    /// is closed; a recorded at-prompt edge still opens; the pre-paste
    /// re-read skips as gate_closed.
    func testARemoteCoreSayingWorkingClosesAnUnknownTurnOnly() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        XCTAssertEqual(state.buffer.promptGate(surfaceId: surface, isAgentKind: true, agentOwnsTerminal: true,
                                               journalTurnOpen: false, remoteCoreWorking: true, now: at(10)), .closed)
        XCTAssertEqual(state.buffer.promptGate(surfaceId: surface, isAgentKind: true, agentOwnsTerminal: true,
                                               journalTurnOpen: false, remoteCoreWorking: false, now: at(10)), .unknown)
        let gate = MailboxStdinDelivery.Gate(ownsTerminal: true, remoteCoreWorking: true, now: at(10))
        XCTAssertEqual(MailboxStdinDelivery.typedDecision(state: state, surfaceId: surface, gate: gate,
                                                          input: MailboxDoorbell.Input()),
                       .skip(reason: "gate_closed"))
        XCTAssertEqual(MailboxStdinDelivery.gateHold(state: state, surfaceId: surface, gate: gate, journalSince: nil)?.code,
                       "core_working")
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: true, at: at(5))
        XCTAssertEqual(state.buffer.promptGate(surfaceId: surface, isAgentKind: true, agentOwnsTerminal: true,
                                               journalTurnOpen: false, remoteCoreWorking: true, now: at(10)), .open,
                       "a recorded at-prompt edge wins over the core's working (C11H-123)")
    }

    /// The ticket's sequence: ring, Codex's turn end, new mail a minute
    /// later. It rings at once, well inside the turnless interval.
    func testNewMailAfterTheRungTurnEndsRingsAgain() {
        let (state, surface, ringEpoch) = codexRung(via: .hcInput)
        XCTAssertEqual(gate(state, surface, now: at(30)), .closed, "the ring's Return started Codex's turn")
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: true, at: at(40))
        XCTAssertEqual(gate(state, surface, now: at(100)), .open)
        XCTAssertNotEqual(state.buffer.ringEpoch(surfaceId: surface), ringEpoch, "the turn end opened a new idle period")
        XCTAssertEqual(decide(state, surface, unread: ["a", "b"], now: at(100)), .ring)
        XCTAssertEqual(decide(state, surface, unread: ["a"], now: at(100)), .skip(reason: "already_covered"),
                       "mail the ring covered is not rung again")
    }

    /// A key event's Return reported its own submit edge; recording the
    /// ring does not add a second one.
    func testKeyEventRingRecordsNoSecondSubmit() {
        let (state, surface, ringEpoch) = codexRung(via: .keyEvent)
        XCTAssertEqual(state.buffer.ringEpoch(surfaceId: surface), ringEpoch)
        XCTAssertNil(state.buffer.workingDecayDeadline(surfaceId: surface))
        XCTAssertEqual(state.doorbell.ledger(for: surface).coveredIds, ["a"])
    }
}

/// C11-557: an OpenCode 2 hold after an ambiguous native failure. The
/// exact snapshot stays off typed delivery while c11 waits for the plugin to
/// reconnect and replay the same attempt, but only for a bounded time.
final class OpenCodeHeldAttemptTests: XCTestCase {
    private let hold = MailboxNativeDoorbell.openCodeReplayHold
    private let failedAt = Date(timeIntervalSince1970: 1_000)
    private let ambiguous = ["native_timeout", "native_disconnected", "native_write_failed",
                             "native_replaced", "native_unavailable", "native_unconfirmed", "native_rejected"]

    private func openCode2(replay: Bool = true) -> MailboxNativeDoorbell.Registration {
        .init(id: UUID(), panelID: UUID(), agentPID: 123, processStart: 456,
              sessionID: UUID().uuidString, route: .opencodePlugin, canQueue: false,
              supportsAttemptReplay: replay)
    }

    private func held(_ reg: MailboxNativeDoorbell.Registration, _ reason: String) -> MailboxNativeDoorbell.Fallback {
        .init(registration: reg, ids: ["mail-a"], reason: reason, failedAt: failedAt)
    }

    func testBoundIsAMinute() {
        XCTAssertEqual(hold, 60)
    }

    /// The plugin never re-subscribes: the snapshot, and later mail with it,
    /// is offered to the typed gate once the bound passes.
    func testAmbiguousHoldLiftsForTypedDeliveryAfterTheBound() {
        let reg = openCode2()
        for reason in ambiguous {
            let fallback = held(reg, reason)
            XCTAssertEqual(fallback.typedHoldUntil, failedAt.addingTimeInterval(hold), reason)
            XCTAssertTrue(fallback.blocksTyped(unreadIDs: ["mail-a"], coveredIDs: [],
                                               now: failedAt.addingTimeInterval(hold - 1)),
                          "\(reason): inside the bound the attempt waits for its replay")
            XCTAssertTrue(fallback.blocksTyped(unreadIDs: ["mail-a", "mail-b"], coveredIDs: [],
                                               now: failedAt.addingTimeInterval(hold - 1)),
                          "\(reason): later mail waits with it inside the bound")
            XCTAssertFalse(fallback.blocksTyped(unreadIDs: ["mail-a"], coveredIDs: [],
                                                now: failedAt.addingTimeInterval(hold)),
                           "\(reason): the held snapshot is offered again at the bound")
            XCTAssertFalse(fallback.blocksTyped(unreadIDs: ["mail-a", "mail-b"], coveredIDs: [],
                                                now: failedAt.addingTimeInterval(3_600)),
                           "\(reason): it never waits indefinitely")
        }
    }

    /// The stream that failed the attempt stays off native for those IDs at
    /// any time, so a wedged open stream cannot loop timeouts and starve the
    /// typed route. Only a new registration replays.
    func testSameStreamStaysOffNativeAndANewRegistrationReplays() {
        let reg = openCode2()
        let fallback = held(reg, "native_timeout")
        XCTAssertTrue(fallback.blocksNative(registrationID: reg.id, unreadIDs: ["mail-a"], coveredIDs: []))
        XCTAssertTrue(fallback.blocksNative(registrationID: reg.id, unreadIDs: ["mail-a"], coveredIDs: [],
                                            arrivingID: "mail-b"))
        XCTAssertFalse(fallback.blocksNative(registrationID: UUID(), unreadIDs: ["mail-a"], coveredIDs: []))

        // A reconnect inside the bound reuses the exact attempt for the same TUI.
        let process = MailboxStdinBuffer.AgentProcess(pid: reg.agentPID, startTime: reg.processStart)
        let attempt = MailboxNativeDoorbell.Attempt(id: UUID(), process: process, ids: ["mail-a"])
        XCTAssertEqual(MailboxNativeDoorbell.reusableAttempt(attempt, process: process, unreadIDs: ["mail-a", "mail-b"]),
                       attempt)
        XCTAssertTrue(fallback.blocksTyped(unreadIDs: ["mail-a"], coveredIDs: [],
                                           now: failedAt.addingTimeInterval(30)),
                      "nothing is typed while a reconnect inside the bound can still replay")
        // A typed ring after the bound covers the snapshot, so a late
        // reconnect finds nothing uncovered to replay.
        XCTAssertFalse(fallback.blocksNative(registrationID: reg.id, unreadIDs: ["mail-a"], coveredIDs: ["mail-a"]))
        XCTAssertTrue(MailboxDoorbellSequence.unreadIsCovered(unreadIds: ["mail-a"], coveredIds: ["mail-a"]))
    }

    /// The half that fixes the symptom: a held look asks for a look at the
    /// bound, so the hold lifts with no other event re-entering the ring.
    func testHeldLookSchedulesALookWhenTheHoldLifts() {
        let fallback = held(openCode2(), "native_disconnected")
        var skips = 0
        var rechecks: [TimeInterval] = []
        func look(at offset: TimeInterval, unread: Set<String> = ["mail-a"]) -> Bool {
            fallback.holdTypedLook(unreadIDs: unread, coveredIDs: [], now: failedAt.addingTimeInterval(offset),
                                   skip: { skips += 1 }, recheck: { rechecks.append($0) })
        }
        XCTAssertTrue(look(at: 10))
        XCTAssertEqual(rechecks, [hold - 10], "a held look re-looks when the hold lifts, measured from the failure")
        XCTAssertTrue(look(at: 40, unread: ["mail-a", "mail-b"]))
        XCTAssertEqual(rechecks, [hold - 10, hold - 40], "every held look asks again, so a replaced token is restored")
        XCTAssertTrue(look(at: hold - 0.01))
        XCTAssertEqual(rechecks.last, 0.05, "a look just before the bound takes one short hop, not a busy loop")
        XCTAssertEqual(skips, 3)
        XCTAssertFalse(look(at: hold), "at the bound the look goes to the typed route")
        XCTAssertEqual(skips, 3)
        XCTAssertEqual(rechecks.count, 3)

        // A definite refusal is held with no timed look, as before.
        let notReady = held(openCode2(), "native_not_ready")
        var notReadyRechecks = 0
        XCTAssertTrue(notReady.holdTypedLook(unreadIDs: ["mail-a"], coveredIDs: [],
                                             now: failedAt.addingTimeInterval(3_600),
                                             skip: {}, recheck: { _ in notReadyRechecks += 1 }))
        XCTAssertEqual(notReadyRechecks, 0)
    }

    /// Grok's case: the typed ring at the bound covered A, B arrived after
    /// it, and the plugin reconnects on the same TUI. The stale attempt X for
    /// A must not be replayed; the new attempt names only B.
    func testCoveredAttemptIsNotRevivedByLaterMail() throws {
        let process = MailboxStdinBuffer.AgentProcess(pid: 123, startTime: 456)
        let stale = MailboxNativeDoorbell.Attempt(id: UUID(), process: process, ids: ["mail-a"])
        let fresh = UUID()
        let attempt = try XCTUnwrap(MailboxNativeDoorbell.attemptSnapshot(
            previous: stale, process: process, unreadIDs: ["mail-a", "mail-b"], coveredIDs: ["mail-a"], newID: fresh))
        XCTAssertEqual(attempt.id, fresh, "a covered attempt is not replayed")
        XCTAssertEqual(attempt.ids, ["mail-b"], "the new attempt names only uncovered mail")

        // Uncovered A, before any typed ring: the same attempt replays, as today.
        XCTAssertEqual(MailboxNativeDoorbell.attemptSnapshot(
            previous: stale, process: process, unreadIDs: ["mail-a", "mail-b"], coveredIDs: []), stale)
        // Nothing uncovered: nothing is delivered.
        XCTAssertNil(MailboxNativeDoorbell.attemptSnapshot(
            previous: stale, process: process, unreadIDs: ["mail-a"], coveredIDs: ["mail-a"]))
        // A different TUI process never inherits the attempt.
        XCTAssertEqual(MailboxNativeDoorbell.attemptSnapshot(
            previous: stale, process: .init(pid: 124, startTime: 9), unreadIDs: ["mail-a"], coveredIDs: [],
            newID: fresh)?.id, fresh)
    }

    /// Grok verify: the ring captured {A covered, B}; during the inbox read
    /// B was claimed and C arrived. Nothing captured is uncovered, so the
    /// ring sends nothing and looks again, which captures C.
    func testAllCoveredSnapshotLooksAgainInsteadOfEnding() {
        let process = MailboxStdinBuffer.AgentProcess(pid: 123, startTime: 456)
        var relooks = 0
        XCTAssertNil(MailboxNativeDoorbell.attemptToSend(
            previous: nil, process: process, unreadIDs: ["mail-a"], coveredIDs: ["mail-a"],
            relook: { relooks += 1 }))
        XCTAssertEqual(relooks, 1, "an all-covered snapshot must look again so later mail is not left waiting")

        let fresh = UUID()
        let next = MailboxNativeDoorbell.attemptToSend(
            previous: nil, process: process, unreadIDs: ["mail-a", "mail-c"], coveredIDs: ["mail-a"],
            newID: fresh, relook: { relooks += 1 })
        XCTAssertEqual(next?.ids, ["mail-c"], "the fresh look names only the new mail")
        XCTAssertEqual(next?.id, fresh)
        XCTAssertEqual(relooks, 1, "a ring with uncovered mail sends and does not look again")
    }

    /// A refusal before any prompt keeps waiting for the plugin's own
    /// readiness or route recovery, as before.
    func testDefiniteRefusalsKeepTheirHold() {
        let reg = openCode2()
        for reason in MailboxNativeDoorbell.Fallback.definiteRefusals {
            let fallback = held(reg, reason)
            XCTAssertNil(fallback.typedHoldUntil, reason)
            XCTAssertTrue(fallback.blocksTyped(unreadIDs: ["mail-a"], coveredIDs: [],
                                               now: failedAt.addingTimeInterval(3_600)), reason)
        }
    }

    /// OpenCode v1, Pi, omp and Claude never had a typed hold; the bound adds none.
    func testOtherRoutesAreUnchanged() {
        let others: [MailboxNativeDoorbell.Registration] = [openCode2(replay: false)] +
            [MailboxNativeDoorbell.Route.piExtension, .ompExtension, .claudeInbox].map {
                .init(id: UUID(), panelID: UUID(), agentPID: 123, processStart: 456,
                      sessionID: UUID().uuidString, route: $0, canQueue: false)
            }
        for reg in others {
            let fallback = held(reg, "native_timeout")
            XCTAssertNil(fallback.typedHoldUntil, reg.route.rawValue)
            for offset in [0.0, hold - 1, hold, 3_600] {
                XCTAssertFalse(fallback.blocksTyped(unreadIDs: ["mail-a"], coveredIDs: [],
                                                    now: failedAt.addingTimeInterval(offset)), reg.route.rawValue)
            }
            XCTAssertTrue(fallback.blocksNative(registrationID: reg.id, unreadIDs: ["mail-a"], coveredIDs: []))
        }
    }
}

/// C11H-304, C11H-306: mail to a panel with no screen. hc's status says whether the agent is at its prompt; at its
/// prompt a read of hc's paint says what the composer holds, and only a composer read as empty or a dim suggestion
/// is rung. Holds have names that say why and look again on the held series.
final class MailboxHeadlessHoldTests: XCTestCase {
    private typealias Read = MailboxHeadlessPrompt.Read

    private func composer(_ state: PromptInputState, _ text: String? = nil, why: String? = nil) -> HCComposerObservation {
        HCComposerObservation(state: state, why: why, composer: text)
    }

    func testHCStatusThenTheComposerReadDecide() {
        XCTAssertEqual(MailboxHeadlessPrompt.read(standing: .blocked, composer: nil), Read(prompt: .dialog))
        XCTAssertEqual(MailboxHeadlessPrompt.read(standing: .notReady, composer: composer(.empty)),
                       Read(prompt: nil, hold: "headless_status"), "mid-turn: held, whatever was read")
        XCTAssertNil(MailboxHeadlessPrompt.read(standing: .hcIdle, composer: nil), "idle and not read yet: read first")
        XCTAssertEqual(MailboxHeadlessPrompt.read(standing: .hcIdle, composer: composer(.empty)), Read(prompt: .empty))
        XCTAssertEqual(MailboxHeadlessPrompt.read(standing: .hcIdle, composer: composer(.suggestion)), Read(prompt: .suggestion))
        XCTAssertEqual(MailboxHeadlessPrompt.read(standing: .hcIdle, composer: composer(.draft, "half typed")),
                       Read(prompt: .draft, composer: "half typed"))
        XCTAssertEqual(MailboxHeadlessPrompt.read(standing: .hcIdle, composer: composer(.dialog)), Read(prompt: .dialog))
        XCTAssertEqual(MailboxHeadlessPrompt.read(standing: .hcIdle, composer: composer(.unknown, why: "paint_autowrap")),
                       Read(prompt: nil, hold: "composer_unread", why: "paint_autowrap"))
        XCTAssertEqual(MailboxHeadlessPrompt.read(standing: .hcIdle, composer: composer(.unavailable, why: "busy")),
                       Read(prompt: nil, hold: "composer_unread", why: "busy"))
    }

    /// C11-790: hc's idle and its blocked decide alone. Any other word of hc's is settled by the agent's own turn
    /// reports, and a terminal c11 cannot reach is never rung.
    func testTheAgentsOwnReportsSettleWhatHCDoesNotCallIdle() {
        typealias Prompt = MailboxHeadlessPrompt
        for gate in [MailboxStdinBuffer.PromptGate.open, .unknown, .closed] {
            XCTAssertEqual(Prompt.standing(reachable: true, hc: .ready, gate: gate), .hcIdle)
            XCTAssertEqual(Prompt.standing(reachable: true, hc: .blocked, gate: gate), .blocked)
            XCTAssertEqual(Prompt.standing(reachable: false, hc: .ready, gate: gate), .notReady)
        }
        XCTAssertEqual(Prompt.standing(reachable: true, hc: .waiting, gate: .open), .turnEnded)
        XCTAssertEqual(Prompt.standing(reachable: true, hc: .waiting, gate: .unknown), .unknown)
        XCTAssertEqual(Prompt.standing(reachable: true, hc: .waiting, gate: .closed), .notReady)
    }

    /// The bounds. A working row outranks the agent's own turn end only for so long; where nothing reports the
    /// turn, a working row always holds, and a screen that cannot say holds until it has stood still for the ceiling.
    func testHowLongTheScreenHoldsAnEmptyComposer() {
        typealias Prompt = MailboxHeadlessPrompt
        let bound = Prompt.turnEndedBound, ceiling = MailboxIdleScreen.ceiling
        func admits(_ standing: Prompt.Standing, _ idle: MailboxIdleScreen.Verdict, held: TimeInterval = 0,
                    still: TimeInterval = 0) -> Bool {
            Prompt.screenAdmits(standing, idleScreen: idle, heldFor: held, stillFor: still)
        }
        XCTAssertLessThan(bound, 50, "the held series looks 50 s in: the mail goes within a minute")
        XCTAssertTrue(admits(.turnEnded, .idle))
        XCTAssertTrue(admits(.turnEnded, .unread))
        XCTAssertFalse(admits(.turnEnded, .liveTurn, held: bound - 1))
        XCTAssertTrue(admits(.turnEnded, .liveTurn, held: bound))
        XCTAssertTrue(admits(.unknown, .idle))
        XCTAssertFalse(admits(.unknown, .unread, held: 10 * ceiling, still: ceiling - 1), "a screen that still changes")
        XCTAssertTrue(admits(.unknown, .unread, still: ceiling))
        XCTAssertFalse(admits(.unknown, .liveTurn, held: 10 * ceiling, still: 10 * ceiling))
        XCTAssertFalse(admits(.notReady, .idle, held: 10 * ceiling, still: 10 * ceiling))
        // No bound reaches a draft: the composer is judged first.
        XCTAssertEqual(Prompt.read(standing: .unknown, composer: composer(.draft, "half typed"), heldFor: 10 * ceiling,
                                   stillFor: 10 * ceiling), Read(prompt: .draft, composer: "half typed"))
    }

    func testAnyChangeOnScreenOrAFailedReadRestartsTheStillClock() {
        typealias Still = MailboxHeadlessPrompt.StillScreen
        let second: UInt64 = 1_000_000_000
        let first = Still.next(nil, frame: 1, now: second)
        let same = Still.next(first, frame: 1, now: 601 * second)
        XCTAssertEqual(same?.age(now: 601 * second), 600)
        XCTAssertEqual(Still.next(same, frame: 2, now: 602 * second)?.age(now: 603 * second), 1)
        XCTAssertNil(Still.next(same, frame: nil, now: 602 * second))
    }

    func testAHoldOutranksAnyPromptAndLooksAgain() {
        var input = MailboxDoorbell.Input(prompt: nil, headlessHold: "composer_unread")
        XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "composer_unread"))
        input.prompt = .empty
        XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "composer_unread"), "a hold outranks any prompt")
        for reason in ["composer_unread", "headless_status", "stranded"] {
            let plan = MailboxDoorbellSequence.plan(decision: .skip(reason: reason), attempts: [], now: Date(),
                                                    busyExhausted: false, strandedDoorbell: false)
            XCTAssertNotEqual(plan.rearm, .none, "\(reason): looks again")
            XCTAssertEqual(plan.relook, reason)
        }
    }

    /// The checks a headless ring asks of fresh reads: before the text an empty composer or a dim suggestion;
    /// before the Return exactly the doorbell line.
    func testTheRingsReadsAdmitOnlyAnEmptyComposerThenExactlyTheLine() {
        XCTAssertTrue(MailboxHeadlessPrompt.admitsText(composer(.empty)))
        XCTAssertTrue(MailboxHeadlessPrompt.admitsText(composer(.suggestion)))
        for state in [PromptInputState.draft, .dialog, .unknown, .unavailable] {
            XCTAssertFalse(MailboxHeadlessPrompt.admitsText(composer(state, "x")), "\(state)")
        }
        XCTAssertTrue(MailboxHeadlessPrompt.admitsReturn(composer(.draft, MailboxDoorbell.text)))
        for read in [composer(.draft, MailboxDoorbell.text + " x"), composer(.draft, "x " + MailboxDoorbell.text),
                     composer(.draft, String(MailboxDoorbell.text.dropLast(4))), composer(.empty), composer(.dialog),
                     composer(.unknown)] {
            XCTAssertFalse(MailboxHeadlessPrompt.admitsReturn(read), "\(read)")
        }
    }

    func testAStrandedLineInAPanelWithNoScreenIsNeverTypedOver() {
        var input = MailboxDoorbell.Input(prompt: .empty, headless: true, headlessStranded: true)
        XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "stranded"))
        input.rungThisEpoch = true
        input.turnlessReringDue = true
        XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "stranded"), "the turnless re-ring does not retype it")
        input.unreadIds = ["A"]
        input.coveredIds = ["A"]
        XCTAssertEqual(MailboxDoorbell.decide(input), .skip(reason: "already_covered"))
        var cleared = MailboxDoorbell.Input(prompt: .empty, headless: true, headlessStranded: false)
        XCTAssertEqual(MailboxDoorbell.decide(cleared), .ring, "a read without the line, or a new idle period, ends it")
        cleared.headless = false
        cleared.headlessStranded = true
        XCTAssertEqual(MailboxDoorbell.decide(cleared), .ring, "with a screen, the screen's stranded look decides")
    }

    func testDeliveredOnlyOnTheAgentsEvidence() {
        func receipt(_ body: Int, _ ret: Bool) -> HCWriteReceipt {
            HCWriteReceipt(operationID: UUID(), attachmentGeneration: 1, bodyBytesWritten: body, returnWritten: ret)
        }
        let line = HCInputOutcome.written(receipt(44, false))
        let enter = HCInputOutcome.written(receipt(0, true))
        func result(_ text: HCInputOutcome, read: Bool = true, ret: HCInputOutcome? = enter,
                    verdict: SendSubmitConfirmation.Verdict? = nil) -> MailboxHeadlessPrompt.Result {
            MailboxHeadlessPrompt.result(text: text, lineRead: read, returnOutcome: ret, verdict: verdict)
        }
        XCTAssertEqual(result(line, verdict: .confirmed("hc_status")), .delivered)
        XCTAssertEqual(result(line, verdict: .unconfirmed("no_turn_start")), .stranded(why: "no_turn_start"))
        XCTAssertEqual(result(line), .stranded(why: "no_turn_start"), "no verdict is never delivered")
        XCTAssertEqual(result(line, read: false, ret: nil, verdict: .confirmed("hc_status")), .stranded(why: "return_cut"),
                       "the line not read back: no Return, held")
        XCTAssertEqual(result(line, ret: .refused(.guardRefused), verdict: .confirmed("hc_status")), .stranded(why: "return_cut"))
        XCTAssertEqual(result(line, ret: .uncertain(receipt(0, false))), .stranded(why: "return_cut"))
        XCTAssertEqual(result(.uncertain(receipt(12, false)), ret: nil), .stranded(why: "return_cut"))
        XCTAssertEqual(result(.uncertain(receipt(0, false)), ret: nil), .failed(reason: "hc_input_uncertain"))
        XCTAssertEqual(result(.refused(.guardRefused), ret: nil), .failed(reason: "hc_input_guardRefused"))
    }
}

/// C11-710: c11 typed its doorbell line whole and its own check withheld the Return. The write ends as
/// interrupted, so the panel's input pauses, and nothing lifted that pause: every later doorbell was refused and
/// the agent never heard its mail. These run the recovery against a panel that is only a composer, a pause and
/// the keys typed into it.
@MainActor
final class MailboxDoorbellRecoveryTests: XCTestCase {
    private typealias Recovery = MailboxDoorbellRecovery

    @MainActor
    private final class Panel {
        var composer: Recovery.Composer = .line
        /// What the next looks read before the composer's truth (a busy read, then the screen).
        var readings: [Recovery.Composer] = []
        var sameTarget = true
        var owns = true
        var untouched = true
        var canPress = true
        var clearWorks = true
        /// What the composer holds once the clear key has gone out, when someone types right after it.
        var typedAfterClear: Recovery.Composer?
        /// What the looks after the clear key read first (a look that lands mid-redraw).
        var afterKeyReadings: [Recovery.Composer] = []
        /// Another writer's send went to the panel, is going in, or is waiting to, since c11 wrote its line.
        var othersWrote = false
        /// Runs after each look, before anything else: a send that arrives just then.
        var afterLook: (() -> Void)?
        /// Every effect in the order it ran.
        var events: [String] = []
        var keys: [String] = []
        var looks = 0

        var effects: Recovery.Effects {
            Recovery.Effects(
                look: {
                    self.looks += 1
                    self.events.append("look")
                    let composer: Recovery.Composer
                    if !self.keys.isEmpty, !self.afterKeyReadings.isEmpty {
                        composer = self.afterKeyReadings.removeFirst()
                    } else {
                        composer = self.readings.isEmpty ? self.composer : self.readings.removeFirst()
                    }
                    self.afterLook?()
                    return Recovery.Look(sameTarget: self.sameTarget, agentOwnsTerminal: self.owns,
                                         operatorUntouched: self.untouched, composer: composer)
                },
                pressClear: {
                    guard self.canPress else { return false }
                    self.events.append("press")
                    self.keys.append(Recovery.clearKey)
                    if self.clearWorks { self.composer = self.typedAfterClear ?? .empty }
                    return true
                },
                othersWrote: {
                    self.events.append("others")
                    return self.othersWrote
                },
                sleep: { [weak self] _ in await MainActor.run { self?.events.append("sleep") } })
        }
    }

    private func receipt(body: Int, returned: Bool) -> HCWriteReceipt {
        HCWriteReceipt(operationID: UUID(), attachmentGeneration: 1, bodyBytesWritten: body, returnWritten: returned)
    }

    /// The whole recovery: the composer reads as exactly the line, one Ctrl+U clears it, two looks confirm it.
    /// No Return exists anywhere in the sequence, and nothing is paused or lifted (C11-713).
    func testALineWhoseReturnWasWithheldIsCleared() async {
        let panel = Panel()
        let outcome = await Recovery.run(panel.effects)
        XCTAssertEqual(outcome, .recovered)
        XCTAssertEqual(panel.keys, ["ctrl+u"], "one clear key, and never a Return")
        XCTAssertEqual(panel.composer, .empty)
        // The key follows the look that read the line and the check for other writers, with no wait between.
        XCTAssertEqual(Array(panel.events.prefix(3)), ["look", "others", "press"])
        // One empty look is not the proof: a look can land while the agent redraws its composer.
        XCTAssertEqual(panel.looks, 3, "one look before the key, two empty looks after")

        // A busy read just before the key is taken again, and the key still follows a look directly.
        let busy = Panel()
        busy.readings = [.unread]
        let again = await Recovery.run(busy.effects)
        XCTAssertEqual(again, .recovered)
        XCTAssertEqual(Array(busy.events.prefix(5)), ["look", "sleep", "look", "others", "press"])

        // An empty look followed by the line again was a look mid-redraw: the clear is not confirmed.
        let torn = Panel()
        torn.clearWorks = false
        torn.afterKeyReadings = [.empty]
        let unconfirmed = await Recovery.run(torn.effects)
        XCTAssertEqual(unconfirmed, .kept(.clearUnconfirmed))
        XCTAssertEqual(torn.keys, ["ctrl+u"], "the key is pressed once, never again")
    }

    /// Someone else's text is never touched: any composer that is not exactly the line gets no key.
    func testADraftADialogOrAMissingLineTypesNothing() async {
        let cases: [(Recovery.Composer, Recovery.Stop, Int)] = [
            (.other, .lineChanged, 1), (.dialog, .dialog, 1), (.empty, .lineGone, Recovery.looks),
        ]
        for (composer, stop, looks) in cases {
            let panel = Panel()
            panel.composer = composer
            let outcome = await Recovery.run(panel.effects)
            XCTAssertEqual(outcome, .kept(stop), "\(composer)")
            XCTAssertEqual(panel.keys, [], "\(composer)")
            XCTAssertEqual(panel.looks, looks, "\(composer)")
        }
        // The line plus one character an operator typed is other text, not the line.
        XCTAssertEqual(Recovery.composer(state: .draft, text: MailboxDoorbell.text + "x"), .other)
        XCTAssertEqual(Recovery.composer(state: .draft, text: "x " + MailboxDoorbell.text), .other)
        XCTAssertEqual(Recovery.composer(state: .draft, text: String(MailboxDoorbell.text.dropLast(4))), .other)
        XCTAssertEqual(Recovery.composer(state: .draft, text: nil), .other)
        XCTAssertEqual(Recovery.composer(state: .draft, text: MailboxDoorbell.text), .line)
        // A narrow panel wraps the line; that is still the line.
        XCTAssertEqual(Recovery.composer(state: .draft, text: "c11 mail waiting: run c11\n  mailbox recv --ack"), .line)
        XCTAssertEqual(Recovery.composer(state: .empty, text: nil), .empty)
        XCTAssertEqual(Recovery.composer(state: .suggestion, text: nil), .empty)
        XCTAssertEqual(Recovery.composer(state: .dialog, text: nil), .dialog)
        XCTAssertEqual(Recovery.composer(state: .unknown, text: nil), .unread)
        XCTAssertEqual(Recovery.composer(state: .unavailable, text: nil), .unread)
        XCTAssertEqual(Recovery.composer(state: nil, text: nil), .unread)
    }

    /// A screen that cannot be read is not the line. One busy read is taken again; three type nothing.
    func testAnUnreadableScreenIsReadAgainAndThenTypesNothing() async {
        let busyOnce = Panel()
        busyOnce.readings = [.unread]
        let recovered = await Recovery.run(busyOnce.effects)
        XCTAssertEqual(recovered, .recovered)

        let busy = Panel()
        busy.composer = .unread
        let outcome = await Recovery.run(busy.effects)
        XCTAssertEqual(outcome, .kept(.screenUnread))
        XCTAssertEqual(busy.looks, Recovery.looks)
        XCTAssertEqual(busy.keys, [])

        // A line that lands a moment late is read again too.
        let late = Panel()
        late.readings = [.empty, .empty]
        let landed = await Recovery.run(late.effects)
        XCTAssertEqual(landed, .recovered)
    }

    /// The operator's keys, a click, text in the text box, a panel that is no longer the one rung, or an agent
    /// that left the foreground: nothing is typed, whatever the composer reads.
    func testTheOperatorsInputOrAChangedTargetTypesNothing() async {
        let edits: [((Panel) -> Void, Recovery.Stop)] = [
            ({ $0.untouched = false }, .operatorInput),
            ({ $0.sameTarget = false }, .targetChanged),
            ({ $0.owns = false }, .notForeground),
        ]
        for (edit, stop) in edits {
            let panel = Panel()
            edit(panel)
            let outcome = await Recovery.run(panel.effects)
            XCTAssertEqual(outcome, .kept(stop))
            XCTAssertEqual(panel.keys, [])
            XCTAssertEqual(panel.looks, 1, "nothing a later look could change")
        }
        // No terminal to press the key in.
        let gone = Panel()
        gone.canPress = false
        let refused = await Recovery.run(gone.effects)
        XCTAssertEqual(refused, .kept(.clearRefused))
    }

    /// C11-722: a send another writer handed to the port, or that is waiting for it, may not be on screen when
    /// the look reads exactly c11's line. The clear key would wipe that text before its own Return. With any
    /// such write since c11's line, the key is never pressed.
    func testASendThatHasNotReachedTheScreenIsNeverCleared() async {
        // The composer still reads as exactly the line; the other write is known only by its count.
        let sent = Panel()
        sent.othersWrote = true
        let outcome = await Recovery.run(sent.effects)
        XCTAssertEqual(outcome, .kept(.otherWriter))
        XCTAssertEqual(sent.keys, [], "their text is not c11's to clear")
        XCTAssertEqual(sent.events, ["look", "others"], "asked in the same step as the look, and nothing after it")

        // It arrives between the look and the key: the check is after the look, so it is still caught.
        let racing = Panel()
        racing.afterLook = { racing.othersWrote = true }
        let raced = await Recovery.run(racing.effects)
        XCTAssertEqual(raced, .kept(.otherWriter))
        XCTAssertEqual(racing.keys, [])

        // Nothing typed, so it does not count toward the limit, and the line stays marked.
        var ledger = MailboxDoorbell.Ledger()
        ledger.strandedPending = true
        ledger.withheldLine = true
        Recovery.record(outcome, in: &ledger)
        XCTAssertEqual(ledger.withheldRecoveries, 0)
        XCTAssertTrue(ledger.strandedPending && ledger.withheldLine)
    }

    /// The clear is vouched for only once two looks read the composer empty. A line that is still there after
    /// the key, or a screen that cannot be read, leaves the line marked; the key is not pressed again.
    func testAClearThatNoLookConfirmsLeavesTheLineMarked() async {
        let panel = Panel()
        panel.clearWorks = false
        let outcome = await Recovery.run(panel.effects)
        XCTAssertEqual(outcome, .kept(.clearUnconfirmed))
        XCTAssertEqual(panel.keys, ["ctrl+u"], "the key is pressed once, never again")
        XCTAssertEqual(panel.looks, 1 + Recovery.confirmLooks)

        let dark = Panel()
        dark.typedAfterClear = .unread
        let unread = await Recovery.run(dark.effects)
        XCTAssertEqual(unread, .kept(.clearUnconfirmed))
    }

    /// Text that appears after the clear key is someone else's: c11 presses nothing more.
    func testSomeoneTypingAfterTheClearIsLeftAlone() async {
        for theirs in [Recovery.Composer.other, .dialog] {
            let panel = Panel()
            panel.typedAfterClear = theirs
            let outcome = await Recovery.run(panel.effects)
            XCTAssertEqual(outcome, .overtaken, "\(theirs)")
            XCTAssertEqual(panel.keys, ["ctrl+u"])
        }
        // A send that got in during the looks after the key: an unreadable look there is their redraw.
        let during = Panel()
        during.typedAfterClear = .unread
        during.afterLook = { if !during.keys.isEmpty { during.othersWrote = true } }
        let after = await Recovery.run(during.effects)
        XCTAssertEqual(after, .overtaken)
        XCTAssertEqual(during.keys, ["ctrl+u"])
    }

    /// C11-748: a line whose Return was withheld is still c11's own line. A later look that reads it back
    /// exactly, at an idle prompt, presses Return on it: in the idle period that rang, at the 5-minute re-ring,
    /// and after a turn edge. It is never typed over, never held as a draft, and never parked behind
    /// once-per-idle.
    func testAWithheldLineReadBackExactlyGetsItsReturnAtALaterLook() {
        var input = MailboxDoorbell.Input()
        input.unreadIds = ["a"]
        input.prompt = .draft
        input.withheldLine = true
        let states: [(rung: Bool, stranded: Bool, turnless: Bool)] = [
            (true, true, false), (true, true, true), (true, false, false), (true, false, true),
            (false, true, false), (false, false, false),
        ]
        for state in states {
            input.rungThisEpoch = state.rung
            input.strandedPending = state.stranded
            input.turnlessReringDue = state.turnless
            XCTAssertTrue(MailboxDoorbellSequence.submitsStranded(input, composer: .matches), "\(state)")
            XCTAssertEqual(MailboxDoorbellSequence.look(input, composer: .matches, busyExhausted: false),
                           .submitStranded, "\(state)")
        }
        // The idle period that rang reads the composer for a marked line, whatever the last read believed.
        input.rungThisEpoch = true
        input.strandedPending = false
        input.turnlessReringDue = false
        input.prompt = nil
        XCTAssertTrue(MailboxDoorbellSequence.needsStrandedLook(input), "a read can come before the line is drawn")
        input.withheldLine = false
        XCTAssertFalse(MailboxDoorbellSequence.needsStrandedLook(input), "an unmarked panel stands at once-per-idle")

        // The mark does not hold mail by itself: an emptied composer rings as any empty composer does.
        var emptied = MailboxDoorbell.Input()
        emptied.unreadIds = ["a"]
        emptied.prompt = .empty
        emptied.withheldLine = true
        XCTAssertEqual(MailboxDoorbell.decide(emptied), .ring)
    }

    /// C11-748, the sequence that stranded a line for 139 minutes. The ring writes the line; the check before
    /// the Return looks three times and the agent has not drawn it; the Return is withheld. That no clears
    /// nothing (there is nothing to read), and the looks that follow come on the held series: empty reads look
    /// again, and the first read of exactly the line presses Return.
    func testALineDrawnAfterTheCheckGaveUpIsWaitedForAndThenGetsItsReturn() async {
        // The ring itself: three looks that do not see the line, each worth another, then no Return.
        var looks = 0
        let note = MailboxDoorbellCheckNote()
        var writes: [MailboxDoorbellRing.Write] = []
        let ring = await MailboxDoorbellRing.run(panelID: UUID(), freshRing: true, MailboxDoorbellRing.Effects(
            write: { write, _ in
                writes.append(write)
                return .written(self.receipt(body: write.text.utf8.count, returned: write.submit))
            },
            look: { looks += 1; note.why = "line_not_shown"; return false },
            lookAgain: { note.worthAnotherLook },
            settle: {},
            sleep: { _ in }))
        XCTAssertEqual(looks, MailboxDoorbellRecovery.returnLooks)
        XCTAssertTrue(ring.returnWithheld)
        XCTAssertEqual(writes, [MailboxDoorbellRing.line], "the line went out, and no Return")
        XCTAssertTrue(Recovery.waitsForLine(cause: "prompt_changed", check: note.why),
                      "the check never saw the line: nothing is cleared, the Return is still owed")

        // What that ring leaves behind.
        let t0 = Date(timeIntervalSince1970: 1_000)
        let epoch = "1000000|prompt"
        var ledger = MailboxDoorbell.Ledger()
        ledger.beginAttempt(at: t0, epoch: epoch)
        ledger.endAttempt()
        ledger.withheldLine = MailboxDoorbellSequence.withheldLineAfterRing(before: false, freshRing: true,
                                                                             line: ring.line, submit: ring.submit)
        ledger.strandedPending = true
        XCTAssertTrue(ledger.withheldLine)

        /// One look `after` seconds past the ring, reading `prompt` and `composer`.
        func look(after: TimeInterval, prompt: PromptInputState, composer: String?) -> MailboxDoorbellSequence.Look {
            let now = t0.addingTimeInterval(after)
            var input = MailboxDoorbell.Input()
            input.unreadIds = ["a"]
            input.epoch = epoch
            input.now = now
            input.rungThisEpoch = ledger.rung(in: epoch)
            input.turnlessReringDue = MailboxDoorbellSequence.turnlessReringDue(
                at: MailboxDoorbellSequence.turnlessReringAt(ledger: ledger, epoch: epoch), now: now)
            input.strandedPending = ledger.strandedPending
            input.withheldLine = ledger.withheldLine
            input.strandedReturns = ledger.strandedReturnsNotTaken
            input.sinceRing = ledger.rungAt.map { now.timeIntervalSince($0) }
            input.prompt = nil
            XCTAssertTrue(MailboxDoorbellSequence.needsStrandedLook(input), "the look at \(after) s reads the composer")
            input.prompt = prompt
            let compared = prompt == .draft
                ? FeedAnswerComposerCheck.compare(state: .draft, composer: composer, expected: MailboxDoorbell.text) : nil
            let pending = MailboxDoorbellSequence.strandedPendingAfterRead(current: input.strandedPending,
                                                                           prompt: prompt, composer: compared)
            MailboxDoorbellSequence.recordRead(pending: pending, clearsHeadless: false, in: &ledger)
            return MailboxDoorbellSequence.look(input, composer: compared, busyExhausted: false)
        }

        // 0.5 s after the ring the agent has still not drawn the line: held as stranded, on the series.
        var watch: MailboxDoorbellSequence.DraftWatch?
        var at: TimeInterval = MailboxDoorbellSequence.shortRecheck
        var gaps: [TimeInterval] = []
        for _ in 0..<2 {
            let decision = look(after: at, prompt: .empty, composer: nil)
            XCTAssertEqual(decision, .decide(.skip(reason: "stranded")), "at \(at) s: not parked behind once-per-idle")
            let plan = MailboxDoorbellSequence.plan(decision: .skip(reason: "stranded"), attempts: ledger.attempts,
                now: t0.addingTimeInterval(at), busyExhausted: false, strandedDoorbell: false, draftWatch: watch,
                epoch: epoch, unreadIds: ["a"])
            watch = plan.draftWatch
            guard case .after(let gap) = plan.rearm else { return XCTFail("no later look at \(at) s") }
            XCTAssertEqual(plan.relook, "stranded")
            gaps.append(gap)
            at += gap
        }
        XCTAssertEqual(gaps, [5, 15])
        // Then it draws it. The next look reads exactly the line and presses Return.
        XCTAssertEqual(look(after: at, prompt: .draft, composer: MailboxDoorbell.text), .submitStranded)
        XCTAssertLessThan(at, Recovery.lineWait, "inside the time the looks wait for a line")
    }

    /// C11-748: how long the looks wait for a line the agent has not drawn, and what follows. Past the wait the
    /// line is taken as gone and the mail waits as any rung mail does; when once-per-idle lifts, an empty
    /// composer rings. A panel with no marked line is never held this way.
    func testTheWaitForAnUndrawnLineIsBounded() {
        var input = MailboxDoorbell.Input()
        input.unreadIds = ["a"]
        input.rungThisEpoch = true
        input.withheldLine = true
        input.prompt = .empty
        for (since, awaited) in [(0.5, true), (20.5, true), (59.0, true), (60.0, false), (200.0, false)] {
            input.sinceRing = since
            XCTAssertEqual(MailboxDoorbellSequence.awaitsLine(input), awaited, "\(since) s")
            XCTAssertEqual(MailboxDoorbellSequence.look(input, composer: nil, busyExhausted: false),
                           .decide(.skip(reason: awaited ? "stranded" : "once_per_idle")), "\(since) s")
        }
        // A dim suggestion is an empty composer too.
        input.sinceRing = 5
        input.prompt = .suggestion
        XCTAssertTrue(MailboxDoorbellSequence.awaitsLine(input))
        // Once the 5-minute hold lifts, an empty composer rings a fresh line.
        input.prompt = .empty
        input.sinceRing = 300
        input.turnlessReringDue = true
        XCTAssertEqual(MailboxDoorbellSequence.look(input, composer: nil, busyExhausted: false), .decide(.ring))
        // No mark: once-per-idle, as before.
        input.turnlessReringDue = false
        input.sinceRing = 0.5
        input.withheldLine = false
        XCTAssertEqual(MailboxDoorbellSequence.look(input, composer: nil, busyExhausted: false),
                       .decide(.skip(reason: "once_per_idle")))
    }

    /// C11-748: only a check that ran out of looks without seeing the line waits for it. A check that said no
    /// for a reason, a forced no, or an input that refused the Return still gets the clear.
    func testOnlyACheckThatNeverSawTheLineWaitsForIt() {
        for check in ["read_busy", "screen_unread", "line_not_shown"] {
            XCTAssertTrue(Recovery.waitsForLine(cause: "prompt_changed", check: check), check)
            XCTAssertFalse(Recovery.waitsForLine(cause: "hc_input_queueFull", check: check),
                           "the input refused the Return: \(check)")
        }
        for check in ["operator_key", "other_writer", "dialog", "composer_changed", "turn_open", "turn_working",
                      "interruption_settling", "not_foreground", "debug_refusal", MailboxIdleScreen.hold] {
            XCTAssertFalse(Recovery.waitsForLine(cause: "prompt_changed", check: check), check)
        }
        XCTAssertFalse(Recovery.waitsForLine(cause: "prompt_changed", check: nil))
    }

    /// C11-748: c11's own line plus anything else is not c11's line. No look presses Return on it and the clear
    /// never touches it, whatever the ledger believes; text in the text box holds it too.
    func testALinePlusOperatorTextIsNeitherSubmittedNorCleared() async {
        let typed = [MailboxDoorbell.text + "x", MailboxDoorbell.text + " and my note", "x" + MailboxDoorbell.text,
                     String(MailboxDoorbell.text.dropLast()), "my own draft"]
        for text in typed {
            let compared = FeedAnswerComposerCheck.compare(state: .draft, composer: text, expected: MailboxDoorbell.text)
            XCTAssertNotEqual(compared, .matches, text)
            for (rung, stranded, marked, turnless) in [(true, true, true, false), (true, true, true, true),
                                                       (false, false, true, false), (true, false, false, true),
                                                       (false, false, false, false)] {
                var input = MailboxDoorbell.Input()
                input.unreadIds = ["a"]
                input.prompt = .draft
                input.rungThisEpoch = rung
                input.strandedPending = stranded
                input.withheldLine = marked
                input.turnlessReringDue = turnless
                let look = MailboxDoorbellSequence.look(input, composer: compared, busyExhausted: false)
                XCTAssertNotEqual(look, .submitStranded, "\(text) \(rung) \(stranded) \(marked) \(turnless)")
                XCTAssertNotEqual(look, .decide(.ring), "never typed over: \(text)")
            }
            guard Recovery.composer(state: .draft, text: text) == .other else { return XCTFail("\(text) read as the line") }
            let panel = Panel()
            panel.composer = .other
            let outcome = await Recovery.run(panel.effects)
            XCTAssertEqual(outcome, .kept(.lineChanged), text)
            XCTAssertEqual(panel.keys, [], "no clear key for \(text)")
        }
        // Exactly the line in the composer, and unsent text in the panel's text box: still no Return.
        var boxed = MailboxDoorbell.Input()
        boxed.unreadIds = ["a"]
        boxed.prompt = .draft
        boxed.rungThisEpoch = true
        boxed.strandedPending = true
        boxed.withheldLine = true
        boxed.textBoxUnsent = true
        XCTAssertEqual(MailboxDoorbellSequence.look(boxed, composer: .matches, busyExhausted: false),
                       .decide(.skip(reason: "draft")))
    }

    /// C11-748: the operator's quiet window and a dialog hold a stranded line exactly as they hold a ring, for
    /// a line whose Return was withheld too.
    func testTheQuietWindowAndADialogHoldAWithheldLine() {
        var base = MailboxDoorbell.Input()
        base.unreadIds = ["a"]
        base.rungThisEpoch = true
        base.strandedPending = true
        base.withheldLine = true
        base.prompt = .draft

        var typing = base
        typing.focused = true
        typing.operatorKeyAge = 1
        XCTAssertEqual(MailboxDoorbellSequence.look(typing, composer: .matches, busyExhausted: false),
                       .decide(.deferRing(after: 2)), "the operator typed a second ago")
        typing.operatorKeyAge = MailboxDoorbell.quietWindow
        XCTAssertEqual(MailboxDoorbellSequence.look(typing, composer: .matches, busyExhausted: false), .submitStranded,
                       "the window has passed")

        // A dialog over the line: held as a dialog and looked at again, in the idle period that rang too.
        var asked = base
        asked.prompt = .dialog
        XCTAssertEqual(MailboxDoorbellSequence.look(asked, composer: nil, busyExhausted: false),
                       .decide(.skip(reason: "dialog")))
        XCTAssertTrue(MailboxDoorbellSequence.heldComposerReasons.contains("dialog"))
        asked.prompt = .unknown
        XCTAssertEqual(MailboxDoorbellSequence.look(asked, composer: nil, busyExhausted: false),
                       .decide(.skip(reason: "unknown_prompt")))

        // The other holds that outrank a Return, each under its own name.
        var paused = base
        paused.inputPaused = true
        XCTAssertEqual(MailboxDoorbellSequence.look(paused, composer: .matches, busyExhausted: false),
                       .decide(.skip(reason: Recovery.pausedHold)))
        var working = base
        working.turnUnknown = true
        working.idleScreen = .liveTurn
        XCTAssertEqual(MailboxDoorbellSequence.look(working, composer: .matches, busyExhausted: false),
                       .decide(.skip(reason: MailboxIdleScreen.hold)))
    }

    /// C11-748: a Return the agent never takes is pressed at most three times in a row. Then the hold has its
    /// own name and keeps a look on the held series. The count ends with a confirmed clear, a submitted ring
    /// or a fresh ring, and never with a read of the screen.
    func testReturnsTheAgentNeverTakesStopAtTheLimitUnderANamedHold() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        let epoch = "1000000|prompt"
        var ledger = MailboxDoorbell.Ledger()
        ledger.beginAttempt(at: t0, epoch: epoch)
        ledger.endAttempt()
        ledger.strandedPending = true
        func look() -> MailboxDoorbellSequence.Look {
            var input = MailboxDoorbell.Input()
            input.unreadIds = ["a"]
            input.rungThisEpoch = true
            input.strandedPending = ledger.strandedPending
            input.withheldLine = ledger.withheldLine
            input.strandedReturns = ledger.strandedReturnsNotTaken
            input.prompt = .draft
            return MailboxDoorbellSequence.look(input, composer: .matches, busyExhausted: false)
        }
        XCTAssertEqual(Recovery.returnLimit, 3)
        for press in 1...Recovery.returnLimit {
            XCTAssertEqual(look(), .submitStranded, "Return \(press)")
            ledger.recordStrandedReturnNotTaken(at: t0.addingTimeInterval(Double(press)), epoch: epoch)
        }
        XCTAssertEqual(ledger.strandedReturnsNotTaken, 3)
        XCTAssertEqual(ledger.rings(at: t0.addingTimeInterval(4)), 4, "each pressed Return counts under the cap too")
        XCTAssertEqual(look(), .decide(.skip(reason: Recovery.unrecoveredHold)), "no fourth Return")
        XCTAssertEqual(Recovery.unrecoveredHold, "stranded_unrecovered")

        // The hold keeps a look on the held series, named for the trace, and is never called a draft.
        let plan = MailboxDoorbellSequence.plan(decision: .skip(reason: Recovery.unrecoveredHold), attempts: ledger.attempts,
            now: t0.addingTimeInterval(5), busyExhausted: false, strandedDoorbell: true, epoch: epoch, unreadIds: ["a"])
        XCTAssertEqual(plan.rearm, .after(5))
        XCTAssertEqual(plan.relook, Recovery.unrecoveredHold)
        XCTAssertEqual(MailboxHoldNotice.draftHoldCount(relook: plan.relook, queuedIds: ["a"], coveredIds: []), 0)
        XCTAssertNotNil(MailboxHoldNotice.sentence(outcome: "doorbell_skipped", reason: Recovery.unrecoveredHold))

        // A new idle period does not start the Returns again while the same line sits there.
        var later = MailboxDoorbell.Input()
        later.unreadIds = ["a"]
        later.prompt = .draft
        later.strandedReturns = ledger.strandedReturnsNotTaken
        XCTAssertEqual(MailboxDoorbellSequence.look(later, composer: .matches, busyExhausted: false),
                       .decide(.skip(reason: Recovery.unrecoveredHold)))

        // No read of the screen starts the count again: one look that lands mid-redraw must not renew the
        // three Returns. A read without the line ends only the belief that it is there.
        var read = ledger
        MailboxDoorbellSequence.recordRead(pending: false, clearsHeadless: false, in: &read)
        XCTAssertFalse(read.strandedPending)
        XCTAssertEqual(read.strandedReturnsNotTaken, 3, "an empty read is not the end of the line")
        MailboxDoorbellSequence.recordRead(pending: true, clearsHeadless: false, in: &read)
        ledger = read
        XCTAssertEqual(look(), .decide(.skip(reason: Recovery.unrecoveredHold)), "the line reads back: still no Return")

        // What does: a confirmed clear, a submitted ring, or a fresh ring's line going out (its write checks
        // the composer empty first). A fresh attempt that has written nothing yet does not: refused before
        // its first byte, it would leave the old line, with a clean count, to be pressed three more times.
        var cleared = ledger
        Recovery.record(.recovered, in: &cleared)
        XCTAssertEqual(cleared.strandedReturnsNotTaken, 0)
        var submitted = ledger
        MailboxDoorbellSequence.coverAfterSubmit(ledger: &submitted, unread: ["a"])
        XCTAssertEqual(submitted.strandedReturnsNotTaken, 0)
        var fresh = ledger
        fresh.beginAttempt(at: t0.addingTimeInterval(400), epoch: "2000000|prompt")
        XCTAssertEqual(fresh.strandedReturnsNotTaken, 3, "nothing written yet")
        fresh.noteFreshLineWritten()
        XCTAssertEqual(fresh.strandedReturnsNotTaken, 0, "a new line is owed its own three Returns")
        fresh.endAttempt()
        fresh.strandedPending = true
        ledger = fresh
        XCTAssertEqual(look(), .submitStranded)
    }

    /// C11-748: after c11 pressed its clear key and no look confirmed the composer empty, the screen may still
    /// show a line the agent has already dropped. No look presses Return on it (a Return into the emptied
    /// composer would read as taken, and the mail as delivered); the hold is named, and it ends with a
    /// confirmed clear, a submitted ring or a fresh ring.
    func testAClearKeyNothingConfirmedBarsAnyLaterReturn() {
        func input(_ ledger: MailboxDoorbell.Ledger) -> MailboxDoorbell.Input {
            var input = MailboxDoorbell.Input()
            input.unreadIds = ["a"]
            input.rungThisEpoch = true
            input.strandedPending = ledger.strandedPending
            input.withheldLine = ledger.withheldLine
            input.strandedReturns = ledger.strandedReturnsNotTaken
            input.clearUnconfirmed = ledger.clearUnconfirmed
            input.prompt = .draft
            return input
        }
        for outcome in [Recovery.Outcome.kept(.clearUnconfirmed), .overtaken] {
            var ledger = MailboxDoorbell.Ledger()
            ledger.strandedPending = true
            ledger.withheldLine = true
            Recovery.record(outcome, in: &ledger)
            XCTAssertTrue(ledger.clearUnconfirmed, "\(outcome)")
            XCTAssertFalse(MailboxDoorbellSequence.submitsStranded(input(ledger), composer: .matches), "\(outcome)")
            XCTAssertEqual(MailboxDoorbellSequence.look(input(ledger), composer: .matches, busyExhausted: false),
                           .decide(.skip(reason: Recovery.unrecoveredHold)), "\(outcome)")
            var again = ledger
            again.beginAttempt(at: Date(timeIntervalSince1970: 2_000), epoch: "2|prompt")
            XCTAssertTrue(again.clearUnconfirmed, "a fresh attempt that has written nothing lifts nothing")
            again.noteFreshLineWritten()
            XCTAssertFalse(again.clearUnconfirmed, "a fresh line went out: its write read the composer empty")
            again = ledger
            MailboxDoorbellSequence.coverAfterSubmit(ledger: &again, unread: ["a"])
            XCTAssertFalse(again.clearUnconfirmed)
            again = ledger
            Recovery.record(.recovered, in: &again)
            XCTAssertFalse(again.clearUnconfirmed)
        }
        // A recovery that pressed nothing leaves the line c11's to finish.
        for stop in [Recovery.Stop.lineGone, .screenUnread, .otherWriter, .operatorInput, .limit, .harness, .dialog] {
            var ledger = MailboxDoorbell.Ledger()
            ledger.strandedPending = true
            ledger.withheldLine = true
            Recovery.record(.kept(stop), in: &ledger)
            XCTAssertFalse(ledger.clearUnconfirmed, stop.rawValue)
            XCTAssertEqual(MailboxDoorbellSequence.look(input(ledger), composer: .matches, busyExhausted: false),
                           .submitStranded, stop.rawValue)
        }
    }

    /// C11-748: a ring the operator's input cut short is not dropped. A Return that went out just before their
    /// input counts as pressed (toward the limit when the line was already in the composer), and whenever
    /// c11's line may still be there the panel is looked at again.
    func testARingCutShortByTheOperatorIsCountedAndLookedAtAgain() {
        let now = Date(timeIntervalSince1970: 1_000)
        func after(_ edit: (inout MailboxDoorbell.Ledger) -> Void, stranded: String?, returned: Bool)
            -> (relook: Bool, ledger: MailboxDoorbell.Ledger) {
            var ledger = MailboxDoorbell.Ledger()
            edit(&ledger)
            let relook = MailboxDoorbellSequence.cutShortByOperator(ledger: &ledger, strandedEpoch: stranded,
                                                                    returnWritten: returned, at: now)
            return (relook, ledger)
        }
        // The Return of a line already in the composer: written or not, the line is looked at again.
        var cut = after({ $0.strandedPending = true }, stranded: "1|prompt", returned: true)
        XCTAssertTrue(cut.relook)
        XCTAssertEqual(cut.ledger.strandedReturnsNotTaken, 1, "pressed, and nothing waited to see it taken")
        XCTAssertEqual(cut.ledger.rings(at: now), 1, "and under the cap")
        cut = after({ $0.strandedPending = true }, stranded: "1|prompt", returned: false)
        XCTAssertTrue(cut.relook)
        XCTAssertEqual(cut.ledger.strandedReturnsNotTaken, 0)
        // A fresh ring whose Return went out: the agent may not have taken it, so the line is looked for.
        cut = after({ _ in }, stranded: nil, returned: true)
        XCTAssertTrue(cut.relook)
        XCTAssertTrue(cut.ledger.strandedPending)
        // A fresh ring whose line went out and whose Return did not.
        cut = after({ $0.withheldLine = true }, stranded: nil, returned: false)
        XCTAssertTrue(cut.relook)
        // A fresh ring that wrote nothing leaves nothing to look at.
        cut = after({ _ in }, stranded: nil, returned: false)
        XCTAssertFalse(cut.relook)
        XCTAssertFalse(cut.ledger.strandedPending)
    }

    /// C11-748: the operator typed or clicked in the panel after c11's line went out. Their text may not be
    /// drawn yet, so a read of exactly the line is not believed until the quiet window has passed since their
    /// newest input, whether or not the panel still has focus. Stamps that have not moved since the line wait
    /// for nothing.
    func testOperatorInputSinceTheLineWaitsOutTheQuietWindowFocusedOrNot() {
        typealias Stamps = MailboxDoorbell.Ledger.LineStamps
        let t0 = Date(timeIntervalSince1970: 1_000)
        let before = t0.addingTimeInterval(-600)
        func settle(_ atLine: Stamps?, key: Date?, input: Date?, at: TimeInterval) -> TimeInterval? {
            MailboxDoorbellSequence.operatorSettle(atLine: atLine, keyAt: key, inputAt: input, now: t0.addingTimeInterval(at))
        }
        let atLine = Stamps(keyAt: before, inputAt: nil)
        XCTAssertNil(settle(atLine, key: before, input: nil, at: 0.5), "nothing since the line")
        XCTAssertNil(settle(Stamps(keyAt: nil, inputAt: nil), key: nil, input: nil, at: 0.5), "never touched")
        // A key 0.2 s after the line: 0.3 s old at the first look.
        XCTAssertEqual(settle(atLine, key: t0.addingTimeInterval(0.2), input: nil, at: 0.5) ?? -1, 2.7, accuracy: 0.001)
        // A click counts as a key does, and the newer stamp sets the clock.
        XCTAssertEqual(settle(atLine, key: before, input: t0.addingTimeInterval(1), at: 2) ?? -1, 2, accuracy: 0.001)
        XCTAssertNil(settle(atLine, key: t0.addingTimeInterval(0.2), input: nil, at: 3.2), "quiet for the whole window")
        // A line c11 has no record of writing is held to the window from the newest stamp.
        XCTAssertEqual(settle(nil, key: t0, input: nil, at: 1) ?? -1, 2, accuracy: 0.001)
        XCTAssertNil(settle(nil, key: before, input: nil, at: 0), "their last input is long past")
        XCTAssertNil(settle(nil, key: nil, input: nil, at: 0))

        // At the look, focus does not come into it: the Return waits, as a defer that looks again.
        var input = MailboxDoorbell.Input()
        input.unreadIds = ["a"]
        input.prompt = .draft
        input.rungThisEpoch = true
        input.strandedPending = true
        input.withheldLine = true
        input.operatorSettle = 2.7
        for focused in [false, true] {
            input.focused = focused
            XCTAssertFalse(MailboxDoorbellSequence.submitsStranded(input, composer: .matches), "focused \(focused)")
            XCTAssertEqual(MailboxDoorbellSequence.look(input, composer: .matches, busyExhausted: false),
                           .decide(.deferRing(after: 2.7)), "focused \(focused)")
        }
        input.operatorSettle = nil
        XCTAssertEqual(MailboxDoorbellSequence.look(input, composer: .matches, busyExhausted: false), .submitStranded)
        // The stamps are taken with the line and dropped with a submitted ring.
        var ledger = MailboxDoorbell.Ledger()
        ledger.lineStamps = atLine
        MailboxDoorbellSequence.coverAfterSubmit(ledger: &ledger, unread: ["a"])
        XCTAssertNil(ledger.lineStamps)
    }

    /// C11-748: no Return while another writer's input may follow c11's line undrawn. Until the count of other
    /// writers' writes moves, every byte since the line is c11's own. Once it moves, the panel must stay quiet
    /// for the quiet window before a read of exactly the line is believed.
    func testAnotherWritersInputSinceTheLineHoldsTheReturnUntilThePanelIsQuiet() {
        typealias Note = MailboxDoorbell.Ledger.OthersNote
        let t0 = Date(timeIntervalSince1970: 1_000)
        let atLine = Note(count: 7, movedAt: nil)
        // Nobody else has written since the line.
        var settle = MailboxDoorbellSequence.othersSettle(note: atLine, counted: 7, now: t0.addingTimeInterval(0.5))
        XCTAssertFalse(settle.unsettled)
        XCTAssertEqual(settle.note, atLine)
        // Someone has: the look notes when it saw the count move, and holds.
        settle = MailboxDoorbellSequence.othersSettle(note: atLine, counted: 8, now: t0.addingTimeInterval(5))
        XCTAssertTrue(settle.unsettled)
        XCTAssertEqual(settle.note, Note(count: 8, movedAt: t0.addingTimeInterval(5)))
        let moved = settle.note
        settle = MailboxDoorbellSequence.othersSettle(note: moved, counted: 8, now: t0.addingTimeInterval(7.9))
        XCTAssertTrue(settle.unsettled, "inside the quiet window")
        settle = MailboxDoorbellSequence.othersSettle(note: moved, counted: 8, now: t0.addingTimeInterval(8))
        XCTAssertFalse(settle.unsettled, "quiet for the whole window")
        settle = MailboxDoorbellSequence.othersSettle(note: moved, counted: 9, now: t0.addingTimeInterval(8))
        XCTAssertTrue(settle.unsettled, "another write starts the window again")
        // A line c11 has no note for waits out one window first.
        settle = MailboxDoorbellSequence.othersSettle(note: nil, counted: 3, now: t0)
        XCTAssertTrue(settle.unsettled)
        XCTAssertEqual(settle.note, Note(count: 3, movedAt: t0))
        // A panel c11 cannot count for is judged as before the count existed.
        settle = MailboxDoorbellSequence.othersSettle(note: atLine, counted: nil, now: t0)
        XCTAssertFalse(settle.unsettled)
        XCTAssertEqual(settle.note, atLine)

        // Held, the line stays c11's own stranded line: looked at again, never submitted, never a draft.
        var input = MailboxDoorbell.Input()
        input.unreadIds = ["a"]
        input.prompt = .draft
        input.othersUnsettled = true
        for (rung, stranded, marked) in [(true, true, true), (true, true, false), (false, false, false)] {
            input.rungThisEpoch = rung
            input.strandedPending = stranded
            input.withheldLine = marked
            XCTAssertFalse(MailboxDoorbellSequence.submitsStranded(input, composer: .matches))
            XCTAssertEqual(MailboxDoorbellSequence.look(input, composer: .matches, busyExhausted: false),
                           .decide(.skip(reason: "stranded")), "\(rung) \(stranded) \(marked)")
        }
        input.othersUnsettled = false
        XCTAssertEqual(MailboxDoorbellSequence.look(input, composer: .matches, busyExhausted: false), .submitStranded)

        // The note is taken at the line's write and dropped with a submitted ring.
        var ledger = MailboxDoorbell.Ledger()
        ledger.othersNote = moved
        MailboxDoorbellSequence.coverAfterSubmit(ledger: &ledger, unread: ["a"])
        XCTAssertNil(ledger.othersNote)
    }

    /// C11-713: the line and its Return are two writes. What sets and ends the mark is how those writes ended,
    /// never one read of the screen.
    func testTheMarkFollowsTheLinesWriteAndItsReturnsWrite() {
        func after(_ before: Bool, fresh: Bool = true, line: HCInputOutcome?, submit: HCInputOutcome? = nil) -> Bool {
            MailboxDoorbellSequence.withheldLineAfterRing(before: before, freshRing: fresh, line: line, submit: submit)
        }
        let line = HCInputOutcome.written(receipt(body: 44, returned: false))
        XCTAssertTrue(after(false, line: line), "the line went out and its Return was never asked for")
        XCTAssertTrue(after(false, line: line, submit: .refused(.guardRefused)), "the Return's own check refused it")
        XCTAssertTrue(after(false, line: line, submit: .uncertain(receipt(body: 0, returned: false))))
        XCTAssertTrue(after(false, line: .uncertain(receipt(body: 20, returned: false))), "interrupted mid-line")
        XCTAssertFalse(after(false, line: .uncertain(receipt(body: 0, returned: false))), "no byte of a line went out")
        XCTAssertFalse(after(false, line: .refused(.guardRefused)))
        // An older withheld line may still be there when a ring writes nothing.
        XCTAssertTrue(after(true, line: .refused(.guardRefused)))
        // A fresh ring whose Return was written read the composer empty first: no older line is left.
        XCTAssertFalse(after(true, line: line, submit: .written(receipt(body: 0, returned: true))))
        // A Return pressed on a stranded line is not a fresh ring and changes nothing.
        XCTAssertTrue(after(true, fresh: false, line: nil, submit: .written(receipt(body: 0, returned: true))))
        XCTAssertFalse(after(false, fresh: false, line: nil, submit: .refused(.guardRefused)))
        // A submitted ring ends it too.
        var ledger = MailboxDoorbell.Ledger()
        ledger.withheldLine = true
        MailboxDoorbellSequence.coverAfterSubmit(ledger: &ledger, unread: ["a"])
        XCTAssertFalse(ledger.withheldLine)
    }

    /// A no that another look cannot change is not asked again.
    func testOnlyANoALookCouldChangeIsWorthAnotherLook() {
        let note = MailboxDoorbellCheckNote()
        for why in ["read_busy", "screen_unread", "line_not_shown"] {
            note.why = why
            XCTAssertTrue(note.worthAnotherLook, why)
        }
        for why in ["operator_input", "target_changed", "not_foreground", "dialog", "composer_changed", "turn_open",
                    "interruption_settling", "debug_refusal", "turn_working", MailboxIdleScreen.hold] {
            note.why = why
            XCTAssertFalse(note.worthAnotherLook, why)
        }
        note.why = nil
        XCTAssertFalse(note.worthAnotherLook)
    }

    /// Only composers whose clear key is proven are cleared. (Only the doorbell asks at all: an agent's send or
    /// the operator's input never reaches the recovery.)
    func testOnlyAComposerWhoseClearKeyIsProvenIsCleared() {
        XCTAssertNil(Recovery.refusal(harness: "codex", recoveries: 0))
        XCTAssertNil(Recovery.refusal(harness: "claude-code", recoveries: 0))
        XCTAssertNil(Recovery.refusal(harness: " Codex ", recoveries: 0))
        XCTAssertNil(Recovery.refusal(harness: "dsh", recoveries: 0))
        for harness in ["grok", "opencode", "pi", "omp", "copilot", ""] {
            XCTAssertEqual(Recovery.refusal(harness: harness, recoveries: 0), .harness, harness)
        }
        XCTAssertEqual(Recovery.refusal(harness: nil, recoveries: 0), .harness)
    }

    /// A panel that keeps withholding cannot loop: three clears in a row, then the line is left. A submitted
    /// ring is the agent taking a doorbell, and starts the count again.
    func testThreeClearsInARowThenTheLineIsLeftUntilARingIsSubmitted() {
        var ledger = MailboxDoorbell.Ledger()
        ledger.strandedPending = true
        ledger.withheldLine = true
        func allowed() -> Recovery.Stop? {
            Recovery.refusal(harness: "codex", recoveries: ledger.withheldRecoveries)
        }
        // Each recovery that pressed the clear key counts, confirmed or not; one that typed nothing does not.
        let counted: [Recovery.Outcome] = [.recovered, .overtaken, .kept(.clearUnconfirmed)]
        for (done, outcome) in counted.enumerated() {
            XCTAssertNil(allowed(), "recovery \(done + 1)")
            Recovery.record(.kept(.screenUnread), in: &ledger)
            Recovery.record(.kept(.lineChanged), in: &ledger)
            Recovery.record(.kept(.otherWriter), in: &ledger)
            Recovery.record(outcome, in: &ledger)
        }
        XCTAssertEqual(Recovery.limit, 3)
        XCTAssertEqual(ledger.withheldRecoveries, 3)
        XCTAssertEqual(allowed(), .limit)
        MailboxDoorbellSequence.coverAfterSubmit(ledger: &ledger, unread: ["a"])
        XCTAssertEqual(ledger.withheldRecoveries, 0)
        XCTAssertNil(allowed())

        // Only a confirmed clear ends the stranded belief and the mark.
        for outcome in [Recovery.Outcome.overtaken, .kept(.clearUnconfirmed), .kept(.dialog), .kept(.lineChanged)] {
            var kept = MailboxDoorbell.Ledger()
            kept.strandedPending = true
            kept.withheldLine = true
            Recovery.record(outcome, in: &kept)
            XCTAssertTrue(kept.strandedPending && kept.withheldLine, "\(outcome)")
        }
        var cleared = MailboxDoorbell.Ledger()
        cleared.strandedPending = true
        cleared.withheldLine = true
        Recovery.record(.recovered, in: &cleared)
        XCTAssertFalse(cleared.strandedPending || cleared.withheldLine)
    }

    #if DEBUG
    /// The Debug seam a guest uses to force a withheld Return: one ring of one panel, then nothing.
    func testTheDebugRefusalIsOneRingOfOnePanel() {
        let refusal = MailboxDoorbellDebugRefusal()
        let panel = UUID()
        let other = UUID()
        XCTAssertFalse(refusal.refuses(panelID: panel), "not armed")
        refusal.arm(panelID: panel)
        XCTAssertFalse(refusal.refuses(panelID: other))
        XCTAssertTrue(refusal.refuses(panelID: panel))
        XCTAssertTrue(refusal.refuses(panelID: panel), "every look of that ring")
        refusal.ringEnded(panelID: panel)
        XCTAssertFalse(refusal.refuses(panelID: panel), "the next ring is checked for real")
        // An arming whose ring never came does not stick: a new one replaces it.
        refusal.arm(panelID: panel)
        refusal.arm(panelID: other)
        XCTAssertFalse(refusal.refuses(panelID: panel))
        XCTAssertTrue(refusal.refuses(panelID: other))
        // C11-748: the forced no can read as a line the check never saw, the no that waits for the line.
        XCTAssertEqual(refusal.reason, "debug_refusal")
        XCTAssertFalse(Recovery.waitsForLine(cause: "prompt_changed", check: refusal.reason))
        refusal.arm(panelID: panel, unseen: true)
        XCTAssertEqual(refusal.reason, "line_not_shown")
        XCTAssertTrue(Recovery.waitsForLine(cause: "prompt_changed", check: refusal.reason))
        refusal.arm(panelID: panel)
        XCTAssertEqual(refusal.reason, "debug_refusal", "each arming names its own")
    }
    #endif
}

/// C11-712: c11 never types its doorbell line into an agent whose turn state it does not know, unless the
/// screen shows that agent idle at an empty prompt.
final class MailboxTurnUnknownTests: XCTestCase {
    private func input(prompt: PromptInputState? = .empty, unknown: Bool = true,
                       idle: MailboxIdleScreen.Verdict? = nil) -> MailboxDoorbell.Input {
        var input = MailboxDoorbell.Input()
        input.unreadIds = ["a"]
        input.prompt = prompt
        input.turnUnknown = unknown
        input.idleScreen = idle
        return input
    }

    /// The rule. An empty composer alone rings only when a report says the agent is at its prompt.
    func testAnUnknownTurnRingsOnlyAScreenReadAsIdle() {
        for prompt in [PromptInputState.empty, .suggestion] {
            XCTAssertEqual(MailboxDoorbell.decide(input(prompt: prompt, idle: .idle)), .ring, "\(prompt)")
            for screen in [MailboxIdleScreen.Verdict.liveTurn, .unread, nil] {
                XCTAssertEqual(MailboxDoorbell.decide(input(prompt: prompt, idle: screen)),
                               .skip(reason: MailboxIdleScreen.hold), "\(prompt) \(String(describing: screen))")
            }
        }
        // A turn c11 knows is at its prompt needs only the composer, as before: a stale spinner row in the
        // scrollback above the composer must not hold mail the agent's own report admits.
        for screen in [MailboxIdleScreen.Verdict.liveTurn, .unread, .idle, nil] {
            XCTAssertEqual(MailboxDoorbell.decide(input(unknown: false, idle: screen)), .ring)
        }
        // The composer's own holds come first and keep their names.
        XCTAssertEqual(MailboxDoorbell.decide(input(prompt: .draft, idle: .liveTurn)), .skip(reason: "draft"))
        XCTAssertEqual(MailboxDoorbell.decide(input(prompt: .dialog, idle: .idle)), .skip(reason: "dialog"))
        // A native route queues inside the agent and types nothing: the rule is about the typed line.
        var native = input(prompt: nil, idle: nil)
        native.nativeRoute = true
        XCTAssertEqual(MailboxDoorbell.decide(native), .ring)
    }

    /// The screen is still read when the turn is unknown (the read is what decides), and the hold looks
    /// again on the held series, since no turn edge may ever come.
    func testTheHoldReadsTheScreenAndLooksAgain() {
        XCTAssertTrue(MailboxDoorbell.needsPrompt(input(prompt: nil)))
        let now = Date(timeIntervalSince1970: 10_000)
        let first = MailboxDoorbellSequence.plan(decision: .skip(reason: MailboxIdleScreen.hold), attempts: [],
            now: now, busyExhausted: false, strandedDoorbell: false, epoch: "e", unreadIds: ["a"])
        XCTAssertEqual(first.arrival, .keep(reason: MailboxIdleScreen.hold))
        XCTAssertEqual(first.rearm, .after(5))
        XCTAssertEqual(first.relook, MailboxIdleScreen.hold)
        var watch = first.draftWatch
        var gaps: [TimeInterval] = []
        var clock = now
        for _ in 0..<14 {
            let next = MailboxDoorbellSequence.plan(decision: .skip(reason: MailboxIdleScreen.hold), attempts: [],
                now: clock, busyExhausted: false, strandedDoorbell: false, draftWatch: watch, epoch: "e", unreadIds: ["a"])
            guard case .after(let gap) = next.rearm else { return XCTFail("the hold stopped looking") }
            gaps.append(gap)
            clock = clock.addingTimeInterval(gap)
            watch = next.draftWatch
        }
        XCTAssertEqual(Array(gaps.prefix(3)), [15, 30, 60])
        XCTAssertEqual(gaps.last, 60, "past ten minutes it still looks once a minute")
    }

    /// The gate's reader sets the flag: unknown only when no report closes or opens the turn, and never for a
    /// panel with no screen, which is rung only on hc's own word that its agent is idle.
    func testTheGateSaysWhenTheTurnIsUnknown() {
        var plain = MailboxDoorbell.Input()
        XCTAssertTrue(MailboxStdinDelivery.turnUnknown(.unknown, input: plain))
        XCTAssertFalse(MailboxStdinDelivery.turnUnknown(.open, input: plain))
        XCTAssertFalse(MailboxStdinDelivery.turnUnknown(.closed, input: plain))
        plain.headless = true
        XCTAssertFalse(MailboxStdinDelivery.turnUnknown(.unknown, input: plain))

        // The last check before any byte re-reads the gate: a ring decided at an open prompt whose turn clock
        // has since been forgotten (a new agent in front) needs the idle screen too.
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        let gate = MailboxStdinDelivery.Gate(isAgentKind: true, ownsTerminal: true, now: Date(timeIntervalSince1970: 500))
        XCTAssertEqual(MailboxStdinDelivery.typedDecision(state: state, surfaceId: surface, gate: gate,
                                                          input: input(unknown: false, idle: .liveTurn)),
                       .skip(reason: MailboxIdleScreen.hold))
        XCTAssertEqual(MailboxStdinDelivery.typedDecision(state: state, surfaceId: surface, gate: gate,
                                                          input: input(unknown: false, idle: .idle)), .ring)
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: true, at: Date(timeIntervalSince1970: 400))
        XCTAssertEqual(MailboxStdinDelivery.typedDecision(state: state, surfaceId: surface, gate: gate,
                                                          input: input(unknown: true, idle: .liveTurn)), .ring,
                       "an at-prompt report is a known turn")
    }

    /// A line c11 left in the composer is not given its Return while the turn is unknown and the screen does
    /// not show the agent idle.
    func testAStrandedLineGetsNoReturnWhileTheTurnIsUnknown() {
        var stranded = input(prompt: .draft, idle: .liveTurn)
        stranded.rungThisEpoch = true
        stranded.strandedPending = true
        XCTAssertFalse(MailboxDoorbellSequence.submitsStranded(stranded, composer: .matches))
        XCTAssertEqual(MailboxDoorbellSequence.look(stranded, composer: .matches, busyExhausted: false),
                       .decide(.skip(reason: MailboxIdleScreen.hold)))
        stranded.idleScreen = .idle
        XCTAssertTrue(MailboxDoorbellSequence.submitsStranded(stranded, composer: .matches))
        // The look that finds the line is still asked for before the screen has been read.
        var unread = stranded
        unread.prompt = nil
        unread.idleScreen = nil
        XCTAssertTrue(MailboxDoorbellSequence.needsStrandedLook(unread))
    }

    /// What the screen says. The rows are the ones the composer read takes: a working Claude Code or Codex
    /// draws its spinner row above an empty composer.
    func testAWorkingScreenIsNotAnIdleScreen() {
        let claudeWorking = [
            "⏺ Bash(sleep 600)",
            "  ⎿  Running…",
            "",
            "✢ Beboppin'… (9m 20s · ↓ 33.4k tokens · thought for 2s)",
            "",
            "────────────────────────────────────────",
            "❯ ",
            "────────────────────────────────────────",
            "  ⏵⏵ bypass permissions on (shift+tab to cycle) · esc to interrupt",
        ]
        let claudeIdle = [
            "⏺ Done.",
            "",
            "✻ Cooked for 2m 5s",
            "",
            "────────────────────────────────────────",
            "❯ ",
            "────────────────────────────────────────",
            "  ⏵⏵ bypass permissions on (shift+tab to cycle)",
        ]
        let codexWorking = ["• Working (2m 04s • esc to interrupt)", "", "› ", "", "  gpt-5 · 84% context left"]
        let codexClipped = ["• Waiting for background terminal (2m 04s • esc", "", "› "]
        let codexIdle = ["• Done.", "", "› ", "", "  gpt-5 · 84% context left"]
        func verdict(_ lines: [String]?, _ harness: String?, complete: Bool = true) -> MailboxIdleScreen.Verdict {
            MailboxIdleScreen.verdict(lines: lines, complete: complete, harness: harness)
        }
        XCTAssertEqual(verdict(claudeWorking, "claude-code"), .liveTurn)
        XCTAssertEqual(verdict(claudeIdle, "claude-code"), .idle)
        XCTAssertEqual(verdict(codexWorking, "codex"), .liveTurn)
        XCTAssertEqual(verdict(codexClipped, "codex"), .liveTurn, "a working row cut short by a narrow panel")
        XCTAssertEqual(verdict(codexIdle, "codex"), .idle)
        XCTAssertEqual(verdict(codexIdle, " Codex "), .idle)
        // Nothing read, a clipped read, or an agent whose working screen c11 does not know: never idle.
        XCTAssertEqual(verdict(nil, "codex"), .unread)
        XCTAssertEqual(verdict([], "codex"), .unread)
        XCTAssertEqual(verdict(codexIdle, "codex", complete: false), .unread)
        for harness in ["grok", "opencode", "pi", "omp", "dsh", nil] {
            XCTAssertEqual(verdict(codexIdle, harness), .unread, harness ?? "nil")
        }
    }

    /// The same judgement on a captured region: the cursor's rows and the bottom rows, either one showing a
    /// live turn. A clipped cursor window is judged from the bottom rows alone.
    func testTheVerdictReadsTheRowsTheComposerReadTook() {
        func rows(_ lines: [String]) -> PromptRegionRows {
            var cells: [PromptRegionCell] = []
            var regionRows: [PromptRegionRow] = []
            var text = Data()
            for (y, line) in lines.enumerated() {
                let start = cells.count
                for character in line {
                    let bytes = Data(String(character).utf8)
                    cells.append(PromptRegionCell(textOffset: text.count, textLength: bytes.count, faint: false))
                    text.append(bytes)
                }
                regionRows.append(PromptRegionRow(screenY: y, cellRange: start..<cells.count, softWrap: false,
                                                  wrapContinuation: false))
            }
            return PromptRegionRows(complete: true, rows: regionRows, cells: cells, text: text)
        }
        func region(cursor: [String], complete: Bool = true, bottom: [String]? = nil) -> PromptRegionSnapshot {
            let window = rows(cursor)
            return PromptRegionSnapshot(cursorX: 2, cursorY: 0, cursorPendingWrap: false, complete: complete,
                                        rows: window.rows, cells: window.cells, text: window.text,
                                        screenBottom: bottom.map(rows))
        }
        let working = ["✢ Beboppin'… (9m 20s)", "", "❯ ", "  esc to interrupt"]
        let idle = ["✻ Cooked for 2m 5s", "", "❯ "]
        XCTAssertEqual(MailboxIdleScreen.verdict(region: region(cursor: working), harness: "claude-code"), .liveTurn)
        XCTAssertEqual(MailboxIdleScreen.verdict(region: region(cursor: idle), harness: "claude-code"), .idle)
        XCTAssertEqual(MailboxIdleScreen.verdict(region: region(cursor: idle, bottom: working), harness: "claude-code"),
                       .liveTurn, "the bottom rows show the turn the cursor's rows missed")
        XCTAssertEqual(MailboxIdleScreen.verdict(region: region(cursor: working, complete: false, bottom: idle),
                                                 harness: "claude-code"), .idle, "a clipped window is not judged")
        XCTAssertEqual(MailboxIdleScreen.verdict(region: region(cursor: idle, complete: false), harness: "claude-code"),
                       .unread)
        XCTAssertEqual(MailboxIdleScreen.verdict(region: region(cursor: idle), harness: "grok"), .unread)
    }

    /// A long task list can sit between a working agent's spinner row and its composer, outside the rows the
    /// composer read takes, and a narrow panel cuts `esc to interrupt` off the last row. Rows that read as idle
    /// are checked against the foot of the whole screen before the agent is called idle.
    func testATaskListBetweenTheWorkingRowAndTheComposerIsStillALiveTurn() {
        let tasks = (1...24).map { "  ⎿  ☐ task \($0)" }
        let composer = ["────────────────────", "❯ ", "────────────────────", "  ⏵⏵ bypass permissions on (shift+tab"]
        let working = ["⏺ Bash(make)", "", "✢ Beboppin'… (9m 20s · ↓ 33.4k tokens)"] + tasks + composer + ["", ""]
        let near = Array(working.suffix(18))
        XCTAssertEqual(MailboxIdleScreen.verdict(lines: near, complete: true, harness: "claude-code"), .idle,
                       "the rows around the composer alone do not show the turn")
        XCTAssertEqual(MailboxIdleScreen.verdict(near: .idle, screen: working), .liveTurn)
        let finished = ["⏺ Done.", "", "✻ Cooked for 9m 20s"] + tasks + composer
        XCTAssertEqual(MailboxIdleScreen.verdict(near: .idle, screen: finished), .idle)
        XCTAssertEqual(MailboxIdleScreen.verdict(near: .idle, screen: nil), .unread, "a screen that could not be read")
        XCTAssertEqual(MailboxIdleScreen.verdict(near: .liveTurn, screen: finished), .liveTurn)
        XCTAssertEqual(MailboxIdleScreen.verdict(near: .unread, screen: finished), .unread)
        // Only the foot is asked: a working row that has scrolled far up the screen is an old one.
        let old = ["✢ Beboppin'… (9m 20s)"] + (1...60).map { "line \($0)" } + composer
        XCTAssertEqual(MailboxIdleScreen.verdict(near: .idle, screen: old), .idle)
        // Above the lowest rows is what the agent last said. Words it quoted there are not a working row.
        let quoted = ["The footer reads esc to interrupt while it works.", "Thinking… is what the row says."]
            + (1...22).map { "line \($0)" } + composer
        XCTAssertEqual(MailboxIdleScreen.verdict(near: .idle, screen: quoted), .idle)
    }

    /// Which rows keep the hold's clock, and which end it: a row that names the hold keeps it whatever kind of
    /// row it is, a ring that only started changes nothing, and a taken ring or a turn c11 knows again ends it.
    func testOnlyATakenRingOrAKnownTurnEndsTheHold() {
        func row(_ reason: String, ring: Bool = false) -> MailboxIdleScreen.HoldRow {
            MailboxIdleScreen.holdRow(ring: ring, reason: reason)
        }
        XCTAssertEqual(row(MailboxIdleScreen.hold), .held)
        XCTAssertEqual(row("started", ring: true), .other, "a ring that started may yet be refused")
        XCTAssertEqual(row("submitted", ring: true), .ended)
        XCTAssertEqual(row("stranded_return", ring: true), .ended)
        XCTAssertEqual(row("gate_closed"), .ended, "the turn is known again")
        XCTAssertEqual(row("unavailable"), .other)
        XCTAssertEqual(row("operator_active"), .other)
    }

    /// The hold keeps the time it began through the rows written between its looks (a ring that started and
    /// was refused, a busy read), so a hold that flickers still reaches the ceiling. A taken ring or a known
    /// turn ends it, and a hold for other mail starts afresh.
    func testAHoldThatFlickersKeepsTheTimeItBegan() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
        var clock = MailboxIdleScreen.holdClock(nil, row: .held, queuedIds: ["a"], now: t0)
        XCTAssertEqual(clock?.began, t0)
        clock = MailboxIdleScreen.holdClock(clock, row: .other, queuedIds: ["a"], now: at(100))
        clock = MailboxIdleScreen.holdClock(clock, row: .held, queuedIds: ["a", "b"], now: at(700))
        XCTAssertEqual(clock?.began, t0, "the row between the two holds did not restart it")
        XCTAssertTrue(MailboxIdleScreen.pastCeiling(since: clock?.began, now: at(700)))
        XCTAssertEqual(clock?.ids, ["a"], "mail that arrived later does not hold the clock open")
        XCTAssertEqual(MailboxIdleScreen.holdClock(clock, row: .held, queuedIds: ["b"], now: at(800))?.began, at(800),
                       "the mail the hold began for is gone: a hold for other mail starts afresh")
        XCTAssertNil(MailboxIdleScreen.holdClock(clock, row: .ended, queuedIds: ["a"], now: at(900)))
    }

    /// An agent whose idle screen c11 cannot read (Grok, OpenCode, Pi) is never rung by the screen check: only
    /// a turn report ends its hold. Its panel says so from the hold's first look, not after ten silent minutes.
    /// Claude Code and Codex, which ring the moment their screen shows them idle, keep the ceiling.
    func testAnAgentWithNoIdleScreenReaderShowsTheLineAtOnce() {
        let began = Date(timeIntervalSince1970: 1_000)
        func count(_ harness: String?, after seconds: TimeInterval, since: Date? = began, covered: Set<String> = []) -> Int {
            MailboxIdleScreen.panelCount(since: since, now: began.addingTimeInterval(seconds), harness: harness,
                                         queuedIds: ["a", "b"], coveredIds: covered)
        }
        for harness in ["grok", "opencode", "pi"] {
            XCTAssertFalse(MailboxIdleScreen.knows(harness: harness), harness)
            XCTAssertEqual(count(harness, after: 0), 2, harness)
            XCTAssertEqual(count(harness, after: 30, covered: ["a"]), 1, "\(harness): covered mail is not waiting on this")
            XCTAssertEqual(count(harness, after: 3_600), 2, harness)
            XCTAssertEqual(count(harness, after: 0, since: nil), 0, "\(harness): no hold, no line")
        }
        XCTAssertEqual(count(nil, after: 0), 2, "a panel whose agent c11 cannot name has no reader either")
        for harness in ["claude-code", "codex"] {
            XCTAssertEqual(count(harness, after: 0), 0, harness)
            XCTAssertEqual(count(harness, after: MailboxIdleScreen.ceiling - 1), 0, harness)
            XCTAssertEqual(count(harness, after: MailboxIdleScreen.ceiling), 2, harness)
        }
    }

    /// A hold that outlasts the ceiling shows a line on the panel: in the mailbox cell's help and label, and
    /// in the drawer. Before it, and for any other hold, there is none.
    func testAHoldPastTheCeilingShowsALineOnThePanel() {
        let began = Date(timeIntervalSince1970: 1_000)
        func count(after seconds: TimeInterval, covered: Set<String> = []) -> Int {
            MailboxIdleScreen.panelCount(since: began, now: began.addingTimeInterval(seconds), harness: "claude-code",
                                         queuedIds: ["a", "b"], coveredIds: covered)
        }
        XCTAssertEqual(MailboxIdleScreen.ceiling, 600)
        XCTAssertEqual(count(after: 0), 0)
        XCTAssertEqual(count(after: MailboxIdleScreen.ceiling - 1), 0)
        XCTAssertEqual(count(after: MailboxIdleScreen.ceiling), 2)
        XCTAssertEqual(count(after: 3_600, covered: ["a"]), 1, "mail a ring already covered is not waiting on this")
        XCTAssertEqual(MailboxIdleScreen.panelCount(since: nil, now: began, harness: "claude-code", queuedIds: ["a"],
                                                    coveredIds: []), 0)

        let one = MailboxHoldCopy.drawerBanner(heldBehindDraft: 0, heldTurnUnknown: 1)
        let two = MailboxHoldCopy.drawerBanner(heldBehindDraft: 0, heldTurnUnknown: 2)
        XCTAssertEqual(one, MailboxHoldNotice.turnUnknownLine(count: 1))
        XCTAssertNotNil(one)
        XCTAssertNotEqual(one, two)
        XCTAssertNil(MailboxHoldCopy.drawerBanner(heldBehindDraft: 0, heldTurnUnknown: 0))
        XCTAssertEqual(MailboxHoldCopy.cellHelp(linesBeforeHold: ["2 received"], heldBehindDraft: 0, heldTurnUnknown: 2),
                       ["2 received", two!])
        XCTAssertTrue(MailboxHoldCopy.cellAccessibility(unread: 2, received: 2, heldBehindDraft: 0, heldTurnUnknown: 2)
            .hasSuffix(two!))
        // A draft hold keeps its own line, first.
        XCTAssertEqual(MailboxHoldCopy.drawerBanner(heldBehindDraft: 1, heldTurnUnknown: 2),
                       MailboxHoldNotice.panelLine(count: 1))

        // The cell's model carries it, and a receipt that takes the last unread mail ends it.
        let model = MailboxBadgeModel(panelId: UUID())
        model.apply(MailboxPanelMail.Summary(unread: 2, received: 2), now: began)
        model.setTurnUnknownHold(2)
        XCTAssertEqual(model.heldTurnUnknown, 2)
        model.apply(.empty, now: began)
        XCTAssertEqual(model.heldTurnUnknown, 0)

        // `mailbox status` and the dispatch trace name the hold from its first look.
        XCTAssertNotNil(MailboxHoldNotice.sentence(outcome: "doorbell_skipped", reason: MailboxIdleScreen.hold))
        XCTAssertNotNil(MailboxHoldNotice.sentence(outcome: "doorbell_recheck", reason: MailboxIdleScreen.hold))
    }
}

// C11-742: a flag holds no ring, whoever raised it. A Captain ends a turn that carries an ask by raising its own flag
// and then waits on its delegates' mail; that mail rings at once. The operator's draft and quiet window still hold
// the ring with the flag up. Each case runs a local Claude seat through the real hook mapping, the journal reducer
// and Workspace's own ring decision.
@MainActor
final class MailboxSelfFlagDoorbellTests: XCTestCase {
    private let key = HCTerminalKey(owningCoreID: "local-core", localAddress: "t74")
    private let agentPID: pid_t = 4711
    private let device: dev_t = 0x1234
    private let born: UInt64 = 1_700_000_000_000_000
    private let instance = UUID()

    private final class Seat {
        let workspace: Workspace
        let panel: UUID
        var journal: JournalSnapshot?
        var seq: Int64 = 0
        var rings = 0
        var screen: PromptInputState = .empty
        init(workspace: Workspace, panel: UUID) { self.workspace = workspace; self.panel = panel }
        /// What holds the panel's mail, as `fleet` reads it.
        @MainActor var wait: String? { workspace.mailboxWaitByPanel[panel]?.code }
        @MainActor var flagged: Bool { PanelAttentionIndex.shared.snapshot(workspaceId: workspace.id, surfaceId: panel).isFlagged }
    }

    /// A focused local Claude seat idle at its prompt after one turn: hc reports the agent in front of its
    /// terminal, and the journal has the turn's start and end.
    private func idleClaudeSeat() throws -> Seat {
        let notifications = TerminalNotificationStore.shared
        notifications.configureDirectFlagAuthorizationHandlerForTesting { $0(true) }
        notifications.configureDirectFlagAddHandlerForTesting { _, _ in }
        addTeardownBlock { @MainActor in TerminalNotificationStore.shared.resetDirectFlagDeliveryHandlersForTesting() }
        let workspace = Workspace()
        let panel = try XCTUnwrap(workspace.focusedPanelId)
        let seat = Seat(workspace: workspace, panel: panel)
        _ = try PanelMetadataStore.shared.setMetadata(workspaceId: workspace.id, surfaceId: panel,
            partial: ["mailbox.delivery": "stdin"], mode: .merge, source: .explicit)
        let kind = try XCTUnwrap(HCRemoteStatus.classification(HCForeground(name: "claude", argv: ["claude"])))
        workspace.setDetectedTerminalType(kind, forSurface: panel)
        let pid = agentPID, device = device, born = born
        workspace.mailboxKernel = MailboxAgentForeground.Kernel(
            processInfo: { $0 == pid ? .init(processGroup: pid, terminalForegroundGroup: pid, terminalDevice: device,
                                             isZombie: false, startTime: born) : nil },
            ttyDevice: { $0.hasSuffix("ttys042") ? device : nil },
            isCanonical: { _ in false })
        workspace.hcLocalOwnershipRunForTesting = { compute, deliver in deliver(compute()) }
        // Weak, never unowned: a look the workspace runs after the test lets go of its seat must not abort the runner.
        workspace.mailboxDoorbellScreenForTesting = { [weak seat] _ in seat?.screen ?? .empty }
        workspace.mailboxJournalSnapshotForTesting = { [weak seat] in $0 == panel ? seat?.journal : nil }
        workspace.onMailboxDoorbellRingForTesting = { [weak seat] in if $0 == panel { seat?.rings += 1 } }
        let record = HCTerminalRecord(key: key, state: .running, machineAvailability: .local, pid: 4242,
                                      foreground: HCForeground(pid: agentPID, name: "claude", argv: ["claude"]),
                                      status: "working", statusTimestampMilliseconds: nil, turn: 1, tty: "/dev/ttys042")
        workspace.noteHCLocalMailbox(panelId: panel, record: record)
        XCTAssertEqual(workspace.mailboxDoorbellGateState(surfaceId: panel)?.ownsTerminal, true)
        try hook(seat, "prompt-submit", prompt: "p1")
        try hook(seat, "stop", prompt: "p1")
        XCTAssertEqual(workspace.mailboxDoorbellGateState(surfaceId: panel)?.promptGate, .open, "idle at its prompt")
        XCTAssertEqual(workspace.focusedPanelId, panel)
        return seat
    }

    /// One Claude hook as the CLI journals it: the mapping, the reducer, then the projection's route to the mailbox.
    private func hook(_ seat: Seat, _ subcommand: String, prompt: String) throws {
        var draft = try XCTUnwrap(ClaudeHookMapping.map(subcommand: subcommand,
                                                        object: ["session_id": "claude-session", "prompt_id": prompt]))
        draft.emittedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        draft.panelID = seat.panel
        draft.workspaceID = seat.workspace.id
        seat.seq += 1
        let committed = Int64(Date().timeIntervalSince1970 * 1000) + 1
        let folded = JournalReducer.fold(previous: seat.journal, draft: draft, sequence: seat.seq, committedAtMs: committed,
                                         tick: UInt64(seat.seq), instanceID: instance,
                                         context: JournalContext(eligible: true))
        XCTAssertEqual(folded.effect, .applied, subcommand)
        seat.journal = folded.snapshot
        let result = JournalAppendResult(receipt: JournalReceipt(eventID: draft.eventID, sequence: seat.seq,
            committedAtMs: committed, replayed: false, projectionEffect: folded.effect), changedSnapshot: folded.snapshot)
        let boundary = JournalMailboxBoundary.make(draft: draft, result: result, historical: false, pid: agentPID)
        seat.workspace.noteJournalProjectionForMailbox(folded.snapshot, boundary: boundary, panelID: seat.panel)
    }

    /// The seat raises its own flag, as `c11 raise-flag --panel "$C11_PANEL_ID"` does: it is the flag's caller.
    private func raiseOwnFlag(_ seat: Seat) throws {
        let workspaceId = seat.workspace.id, panel = seat.panel
        addTeardownBlock { @MainActor in PanelAttentionService.shared.remove(workspaceId: workspaceId, surfaceId: panel) }
        _ = try PanelAttentionService.shared.raise(workspaceId: workspaceId, surfaceId: panel,
            reason: "Merge the release branch?", callerPanelId: panel, by: .agent, title: nil)
        XCTAssertTrue(seat.flagged)
        XCTAssertEqual(PanelMetadataStore.shared.attentionSnapshot(workspaceId: workspaceId, surfaceId: panel)
            .flagCallerPanelId, panel, "the panel raised its own flag")
    }

    private func mail(_ seat: Seat, _ id: String) {
        _ = seat.workspace.deliverOrBufferMailboxStdin(surfaceId: seat.panel, envelopeId: id,
                                                       recipientName: "c11-captain", block: "<c11-msg/>")
    }

    /// The ticket's case: a Captain idle at its prompt with its own flag up gets its delegate's mail at once.
    func testAnIdleClaudeSeatWithItsOwnFlagUpIsRung() throws {
        let seat = try idleClaudeSeat()
        try raiseOwnFlag(seat)
        mail(seat, "01MSELFFLAGRING00000000001")
        XCTAssertEqual(seat.rings, 1, "the seat's own flag does not hold its mail")
        XCTAssertNil(seat.wait, "nothing holds the mail")
    }

    /// An operator's draft in the composer still holds the mail with the flag up; the ring never types into it.
    func testADraftStillHoldsTheMailOfASeatWithItsOwnFlagUp() throws {
        let seat = try idleClaudeSeat()
        try raiseOwnFlag(seat)
        seat.screen = .draft
        mail(seat, "01MSELFFLAGDRAFT0000000001")
        XCTAssertEqual(seat.rings, 0, "the draft holds the mail")
        XCTAssertEqual(seat.wait, "draft", "held as a draft")
        XCTAssertTrue(seat.flagged)
    }

    /// The operator typed in the focused panel moments ago: the ring waits out the quiet window, flag or no flag.
    func testTheOperatorQuietWindowHoldsWithOrWithoutTheSeatsOwnFlag() throws {
        for flagUp in [false, true] {
            let seat = try idleClaudeSeat()
            if flagUp { try raiseOwnFlag(seat) }
            let terminal = try XCTUnwrap(seat.workspace.panels[seat.panel] as? TerminalPanel)
            terminal.surface.lastOperatorKeyAt = Date()
            mail(seat, flagUp ? "01MSELFFLAGQUIET000000001" : "01MSELFFLAGQUIET000000000")
            XCTAssertEqual(seat.rings, 0, "flag up \(flagUp): the quiet window holds the ring")
            XCTAssertEqual(seat.wait, "operator_active", "flag up \(flagUp)")
        }
    }

    // MARK: C11-774: an idle seat nothing would have woken

    private func composer(_ text: String) -> PromptRegionSnapshot {
        let cells = text.unicodeScalars.reduce(into: [PromptRegionCell]()) { cells, scalar in
            let offset = cells.last.map { $0.textOffset + $0.textLength } ?? 0
            cells.append(PromptRegionCell(textOffset: offset, textLength: String(scalar).utf8.count, faint: false, italic: false))
        }
        return PromptRegionSnapshot(cursorX: 2, cursorY: 0, cursorPendingWrap: false, complete: true,
            rows: [PromptRegionRow(screenY: 0, cellRange: 0..<cells.count, softWrap: false, wrapContinuation: false)],
            cells: cells, text: Data(text.utf8))
    }

    /// The operator presses Return on an empty prompt. It starts nothing, so mail that lands behind it rings once
    /// the composer shows that, not two minutes later. A Return that submits text still holds the mail.
    func testAnOperatorsReturnOnAnEmptyPromptDoesNotHoldTheMail() async throws {
        let seat = try idleClaudeSeat()
        var read: (region: PromptRegionSnapshot, state: PromptInputState) = (composer("❯ "), .empty)
        seat.workspace.mailboxComposerReadForTesting = { _ in read }
        var probes: [MailboxNoOpReturn.Probe] = []
        seat.workspace.mailboxNoOpReturnCheckForTesting = { probes.append($1) }
        try await Task.sleep(nanoseconds: 20_000_000)

        let keyAt = Date()
        seat.workspace.noteOperatorReturnKey(surfaceId: seat.panel, at: keyAt)
        seat.workspace.noteMailboxAgentLifecycle(surfaceId: seat.panel, source: .submit, activity: .working, at: keyAt)
        mail(seat, "01MEMPTYRETURN000000000001")
        XCTAssertEqual(seat.rings, 0)
        XCTAssertEqual(seat.wait, "working_edge", "held behind the Return")
        seat.workspace.finishMailboxNoOpReturn(surfaceId: seat.panel, probe: try XCTUnwrap(probes.first))
        XCTAssertEqual(seat.rings, 1, "the empty Return started nothing: the mail rings")

        read = (composer("❯ ship it"), .draft)
        seat.workspace.noteOperatorReturnKey(surfaceId: seat.panel, at: Date())
        XCTAssertEqual(probes.count, 1, "a Return that submits text is a real one")
    }

    /// What c11 itself observes is folded into the seat's journal, as the running app does.
    private func foldsObservations(_ seat: Seat) {
        seat.workspace.journalAppendForTesting = { [weak seat, instance, agentPID] draft in
            guard let seat else { return }
            seat.seq += 1
            let committed = Int64(Date().timeIntervalSince1970 * 1000) + 1
            let folded = JournalReducer.fold(previous: seat.journal, draft: draft, sequence: seat.seq, committedAtMs: committed,
                tick: UInt64(seat.seq), instanceID: instance, context: JournalContext(eligible: true))
            seat.journal = folded.snapshot
            let result = JournalAppendResult(receipt: JournalReceipt(eventID: draft.eventID, sequence: seat.seq,
                committedAtMs: committed, replayed: false, projectionEffect: folded.effect), changedSnapshot: folded.snapshot)
            seat.workspace.noteJournalProjectionForMailbox(folded.snapshot,
                boundary: JournalMailboxBoundary.make(draft: draft, result: result, historical: false, pid: agentPID),
                panelID: seat.panel)
        }
    }

    /// One Esc and its looks, each at the next of `screens`. Returns how many looks it took.
    private func escape(_ seat: Seat, _ screens: [PromptInputState]) -> Int {
        seat.workspace.noteClaudeEscape(surfaceId: seat.panel)
        var taken = 0
        for screen in screens {
            seat.screen = screen
            taken += 1
            if !seat.workspace.takeClaudeEscapeLook(surfaceId: seat.panel) { break }
        }
        return taken
    }

    /// Esc before Claude answers: no hook, no transcript line, and the prompt back in the composer. Two looks at
    /// that screen end the turn. The mail then waits behind the returned prompt, as behind any draft, and rings
    /// once the operator clears it.
    func testAnEscBeforeClaudeAnswersEndsTheTurnAndTheMailRings() async throws {
        let seat = try idleClaudeSeat()
        var idle = MailboxIdleScreen.Verdict.idle
        seat.workspace.mailboxDoorbellIdleScreenForTesting = { _ in idle }
        foldsObservations(seat)
        try hook(seat, "prompt-submit", prompt: "p2")
        mail(seat, "01MESCAPED0000000000000001")
        XCTAssertEqual(seat.wait, "journal_turn")

        idle = .liveTurn
        XCTAssertEqual(escape(seat, Array(repeating: .draft, count: 9)), Workspace.claudeEscapeLooks)
        XCTAssertEqual(seat.journal?.phase, .working, "a working row on screen: the turn runs on")
        idle = .idle
        XCTAssertEqual(escape(seat, [.dialog, .draft]), 1)
        XCTAssertEqual(escape(seat, Array(repeating: .empty, count: 9)), Workspace.claudeEscapeLooks)
        XCTAssertEqual(seat.journal?.phase, .working, "an Esc that closed something in a turn ends nothing")
        XCTAssertEqual(escape(seat, [.draft]), 1)
        seat.workspace.noteMailboxAgentLifecycle(surfaceId: seat.panel, source: .submit, activity: .working)
        XCTAssertFalse(seat.workspace.takeClaudeEscapeLook(surfaceId: seat.panel), "a prompt sent since is not the Esc's to end")
        XCTAssertEqual(seat.journal?.phase, .working)
        XCTAssertEqual(seat.rings, 0)

        // The prompt is seen once it can be read; Esc again clears it, and the check carries on.
        XCTAssertEqual(escape(seat, [.unknown, .draft]), 2)
        XCTAssertEqual(escape(seat, [.empty]), 1)
        XCTAssertEqual(seat.journal?.phase, .idle)
        XCTAssertEqual(seat.rings, 1, "the returned prompt was cleared: the mail rings")

        try hook(seat, "prompt-submit", prompt: "p2b")
        mail(seat, "01MESCAPED0000000000000009")
        XCTAssertEqual(escape(seat, [.draft, .draft]), 2)
        XCTAssertEqual(seat.journal?.phase, .idle)
        XCTAssertEqual(seat.rings, 1, "the returned prompt is the operator's draft")
        // A look's own hold is logged through the dispatcher a test workspace lacks; the next arrival names it.
        mail(seat, "01MESCAPED0000000000000002")
        XCTAssertEqual(seat.wait, "draft")
        XCTAssertEqual(seat.rings, 1)
        seat.screen = .empty
        mail(seat, "01MESCAPED0000000000000003")
        XCTAssertEqual(seat.rings, 2, "cleared: the mail rings")

        // Were the screen ever misread, the turn's own next hook starts it again.
        try await Task.sleep(nanoseconds: 20_000_000)
        try hook(seat, "pre-tool-use", prompt: "p2b")
        XCTAssertEqual(seat.journal?.phase, .working)
        try hook(seat, "stop", prompt: "p2b")
        XCTAssertEqual(seat.journal?.phase, .idle)
        XCTAssertEqual(seat.journal?.turnOutcome, "completed")
        try hook(seat, "prompt-submit", prompt: "p3")
        XCTAssertEqual(seat.journal?.phase, .working, "the next prompt starts a turn as usual")
    }

    /// On a loaded Mac the prompt's hook, and Claude's redraw, can come after the first look. The check waits for them.
    func testAnEscIsStillCheckedWhenThePromptsHookLandsLate() async throws {
        let seat = try idleClaudeSeat()
        var idle = MailboxIdleScreen.Verdict.idle
        seat.workspace.mailboxDoorbellIdleScreenForTesting = { _ in idle }
        foldsObservations(seat)
        XCTAssertEqual(escape(seat, [.draft]), 1)
        try await Task.sleep(nanoseconds: 20_000_000)
        try hook(seat, "prompt-submit", prompt: "p2")
        idle = .liveTurn
        XCTAssertTrue(seat.workspace.takeClaudeEscapeLook(surfaceId: seat.panel), "the working row is not gone yet")
        idle = .idle
        XCTAssertTrue(seat.workspace.takeClaudeEscapeLook(surfaceId: seat.panel), "the prompt is back")
        XCTAssertEqual(seat.journal?.phase, .working)
        XCTAssertFalse(seat.workspace.takeClaudeEscapeLook(surfaceId: seat.panel))
        XCTAssertEqual(seat.journal?.phase, .idle)
    }

    /// Esc pressed again before the first look clears a returned prompt no look saw. Two idle looks still end the
    /// turn; a working row between them does not.
    func testAFastDoubleEscEndsTheTurn() async throws {
        let seat = try idleClaudeSeat()
        var idle = MailboxIdleScreen.Verdict.liveTurn
        seat.workspace.mailboxDoorbellIdleScreenForTesting = { _ in idle }
        foldsObservations(seat)
        try hook(seat, "prompt-submit", prompt: "p2")
        mail(seat, "01MDOUBLEESC00000000000001")
        XCTAssertEqual(escape(seat, []), 0)
        XCTAssertEqual(escape(seat, [.empty]), 1)
        idle = .idle
        for _ in 1..<Workspace.claudeEscapeLooks { _ = seat.workspace.takeClaudeEscapeLook(surfaceId: seat.panel) }
        XCTAssertEqual(seat.journal?.phase, .working, "Claude was working after the second Esc")

        XCTAssertEqual(escape(seat, []), 0)
        XCTAssertEqual(escape(seat, [.empty]), 1)
        XCTAssertEqual(seat.journal?.phase, .working, "one look ends nothing")
        XCTAssertFalse(seat.workspace.takeClaudeEscapeLook(surfaceId: seat.panel))
        XCTAssertEqual(seat.journal?.phase, .idle)
        XCTAssertEqual(seat.rings, 1)
    }

    /// Only a Return that sends a prompt after the Esc ends its check: not a new line in the returned prompt, not
    /// a Return on an empty composer, not the prompt's own Return arriving late.
    func testAReturnThatSendsNothingLeavesTheEscCheck() async throws {
        let seat = try idleClaudeSeat()
        seat.workspace.mailboxDoorbellIdleScreenForTesting = { _ in .idle }
        foldsObservations(seat)
        var read: (region: PromptRegionSnapshot, state: PromptInputState) = (composer("❯ ship it"), .draft)
        seat.workspace.mailboxComposerReadForTesting = { _ in read }
        func pressReturn(newline: Bool = false, at: Date = Date()) {
            seat.workspace.noteOperatorReturnKey(surfaceId: seat.panel, at: at, newline: newline)
            seat.workspace.noteMailboxAgentLifecycle(surfaceId: seat.panel, source: .submit, activity: .working, at: at)
        }
        try hook(seat, "prompt-submit", prompt: "p2")
        XCTAssertEqual(escape(seat, []), 0)
        seat.workspace.noteMailboxAgentLifecycle(surfaceId: seat.panel, source: .submit, activity: .working,
                                                 at: Date(timeIntervalSinceNow: -1))
        seat.screen = .draft
        XCTAssertTrue(seat.workspace.takeClaudeEscapeLook(surfaceId: seat.panel), "the prompt's own Return, late")
        pressReturn()
        XCTAssertFalse(seat.workspace.takeClaudeEscapeLook(surfaceId: seat.panel), "a new prompt was sent")
        XCTAssertEqual(seat.journal?.phase, .working)

        XCTAssertEqual(escape(seat, [.draft]), 1)
        pressReturn(newline: true)
        read = (composer("❯ "), .empty)
        pressReturn()
        XCTAssertFalse(seat.workspace.takeClaudeEscapeLook(surfaceId: seat.panel))
        XCTAssertEqual(seat.journal?.phase, .idle, "neither Return sent anything")
    }

    /// A composer c11 cannot read says nothing while the screen is idle. With a working row it says Claude is busy.
    func testAnUnreadComposerWithAWorkingRowEndsTheEscCheck() async throws {
        let seat = try idleClaudeSeat()
        var idle = MailboxIdleScreen.Verdict.idle
        seat.workspace.mailboxDoorbellIdleScreenForTesting = { _ in idle }
        foldsObservations(seat)
        try hook(seat, "prompt-submit", prompt: "p2")
        XCTAssertEqual(escape(seat, [.draft, .unknown]), 2)
        idle = .liveTurn
        XCTAssertFalse(seat.workspace.takeClaudeEscapeLook(surfaceId: seat.panel))
        XCTAssertEqual(seat.journal?.phase, .working)
        idle = .idle
        XCTAssertFalse(seat.workspace.takeClaudeEscapeLook(surfaceId: seat.panel), "the check is over")
        XCTAssertEqual(seat.journal?.phase, .working)
    }

    /// A ring its last check refused is looked at again on the held series, under a named hold. An idle agent
    /// sends no edge that would do it.
    func testARefusedRingIsLookedAtAgain() async throws {
        let seat = try idleClaudeSeat()
        var delays: [TimeInterval] = []
        seat.workspace.mailboxDoorbellDelayScaleForTesting = 0.002
        seat.workspace.onMailboxDoorbellRecheckScheduledForTesting = { delays.append($1) }
        let id = "01MREFUSED0000000000000001"
        mail(seat, id)
        XCTAssertEqual(seat.rings, 1)
        let entry = MailboxStdinBuffer.Entry(id: id, recipientName: "seat", block: "", bufferedAt: Date(),
                                             recipientPanelId: seat.panel)
        for look in 1...2 {
            seat.workspace.lookAgainAfterRefusedRing(surfaceId: seat.panel, attempted: [entry], why: "turn_open",
                                                     started: nil, priorRungEpoch: nil, priorRungAt: nil)
            XCTAssertEqual(seat.wait, MailboxIdleScreen.hold)
            for _ in 0..<200 where seat.rings == look { try await Task.sleep(nanoseconds: 5_000_000) }
            XCTAssertEqual(seat.rings, look + 1, "the look rings again")
        }
        XCTAssertEqual(delays.first, 5)
        seat.workspace.lookAgainAfterRefusedRing(surfaceId: seat.panel, attempted: [entry], why: "read_busy",
                                                 started: nil, priorRungEpoch: nil, priorRungAt: nil)
        XCTAssertEqual(seat.wait, "unknown_prompt")
    }
}

// C11-748: a doorbell line whose Return was withheld recovers. Each case runs a local Claude seat through the real
// hook mapping, the journal reducer and Workspace's own looks: the ring is ended as the one that stranded a line
// for 139 minutes ended (its line out, its Return withheld by a check that never saw the line), and everything
// after that is the production path up to the point where a look asks for the Return. These seats have no
// terminal to write to, so `returns` counts Returns asked for; the Return's own write is proven on a seat with
// a writer (`HCHeadlessDoorbellWireTests`) and in a guest.
@MainActor
final class MailboxStrandedLineTests: XCTestCase {
    private let key = HCTerminalKey(owningCoreID: "local-core", localAddress: "t48")
    private let agentPID: pid_t = 4748
    private let device: dev_t = 0x4748
    private let born: UInt64 = 1_700_000_000_000_000
    private let instance = UUID()

    private final class Seat {
        let workspace: Workspace
        let panel: UUID
        var journal: JournalSnapshot?
        var seq: Int64 = 0
        var rings = 0
        /// Returns a look asked for on a line already in the composer.
        var returns = 0
        /// Reads of the composer.
        var reads = 0
        var screen: PromptInputState = .empty
        var composer: String?
        /// Other writers' writes to the panel.
        var others: UInt64 = 0
        /// Each scheduled look's delay, unscaled.
        var rechecks: [TimeInterval] = []
        var rows: [(reason: String, why: String?)] = []
        init(workspace: Workspace, panel: UUID) { self.workspace = workspace; self.panel = panel }
        /// What holds the panel's mail, as `fleet` reads it.
        @MainActor var wait: String? { workspace.mailboxWaitByPanel[panel]?.code }
        @MainActor var ledger: MailboxDoorbell.Ledger { workspace.mailboxDoorbellLedgerForTesting(surfaceId: panel) }
        /// The agent draws `text` in its composer.
        func draws(_ text: String) { composer = text; screen = .draft }
    }

    /// A local Claude seat idle at its prompt after one turn, with its looks running a thousand times faster
    /// than the clock. `focused` false puts the seat in a second panel the operator is not looking at.
    private func idleClaudeSeat(focused: Bool = true) throws -> Seat {
        let workspace = Workspace()
        let panel: UUID
        if focused {
            panel = try XCTUnwrap(workspace.focusedPanelId)
        } else {
            let pane = try XCTUnwrap(workspace.bonsplitController.allPaneIds.first)
            panel = try XCTUnwrap(workspace.newTerminalSurface(inPane: pane, focus: false)).id
        }
        let seat = Seat(workspace: workspace, panel: panel)
        _ = try PanelMetadataStore.shared.setMetadata(workspaceId: workspace.id, surfaceId: panel,
            partial: ["mailbox.delivery": "stdin"], mode: .merge, source: .explicit)
        let kind = try XCTUnwrap(HCRemoteStatus.classification(HCForeground(name: "claude", argv: ["claude"])))
        workspace.setDetectedTerminalType(kind, forSurface: panel)
        let pid = agentPID, device = device, born = born
        workspace.mailboxKernel = MailboxAgentForeground.Kernel(
            processInfo: { $0 == pid ? .init(processGroup: pid, terminalForegroundGroup: pid, terminalDevice: device,
                                             isZombie: false, startTime: born) : nil },
            ttyDevice: { $0.hasSuffix("ttys048") ? device : nil },
            isCanonical: { _ in false })
        workspace.hcLocalOwnershipRunForTesting = { compute, deliver in deliver(compute()) }
        // Weak, never unowned: a look the workspace runs after the test lets go of its seat must not abort the runner.
        workspace.mailboxDoorbellScreenForTesting = { [weak seat] _ in seat?.reads += 1; return seat?.screen ?? .empty }
        workspace.mailboxDoorbellComposerForTesting = { [weak seat] _ in seat?.composer }
        workspace.mailboxOthersCountForTesting = { [weak seat] _ in seat?.others }
        workspace.mailboxJournalSnapshotForTesting = { [weak seat] in $0 == panel ? seat?.journal : nil }
        workspace.onMailboxDoorbellRingForTesting = { [weak seat] in if $0 == panel { seat?.rings += 1 } }
        workspace.onMailboxStrandedReturnForTesting = { [weak seat] in if $0 == panel { seat?.returns += 1 } }
        workspace.onMailboxDoorbellRecheckScheduledForTesting = { [weak seat] in if $0 == panel { seat?.rechecks.append($1) } }
        workspace.onMailboxDoorbellRowForTesting = { [weak seat] _, _, reason, why in seat?.rows.append((reason, why)) }
        workspace.mailboxDoorbellDelayScaleForTesting = 0.001
        workspace.mailboxQueueLiveWithoutDispatcherForTesting = true
        let record = HCTerminalRecord(key: key, state: .running, machineAvailability: .local, pid: 4242,
                                      foreground: HCForeground(pid: agentPID, name: "claude", argv: ["claude"]),
                                      status: "working", statusTimestampMilliseconds: nil, turn: 1, tty: "/dev/ttys048")
        workspace.noteHCLocalMailbox(panelId: panel, record: record)
        XCTAssertEqual(workspace.mailboxDoorbellGateState(surfaceId: panel)?.ownsTerminal, true)
        try hook(seat, "prompt-submit", prompt: "p1")
        try hook(seat, "stop", prompt: "p1")
        XCTAssertEqual(workspace.mailboxDoorbellGateState(surfaceId: panel)?.promptGate, .open, "idle at its prompt")
        XCTAssertEqual(workspace.focusedPanelId == panel, focused)
        return seat
    }

    /// One Claude hook as the CLI journals it: the mapping, the reducer, then the projection's route to the mailbox.
    private func hook(_ seat: Seat, _ subcommand: String, prompt: String) throws {
        var draft = try XCTUnwrap(ClaudeHookMapping.map(subcommand: subcommand,
                                                        object: ["session_id": "claude-session", "prompt_id": prompt]))
        draft.emittedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        draft.panelID = seat.panel
        draft.workspaceID = seat.workspace.id
        seat.seq += 1
        let committed = Int64(Date().timeIntervalSince1970 * 1000) + 1
        let folded = JournalReducer.fold(previous: seat.journal, draft: draft, sequence: seat.seq, committedAtMs: committed,
                                         tick: UInt64(seat.seq), instanceID: instance,
                                         context: JournalContext(eligible: true))
        XCTAssertEqual(folded.effect, .applied, subcommand)
        seat.journal = folded.snapshot
        let result = JournalAppendResult(receipt: JournalReceipt(eventID: draft.eventID, sequence: seat.seq,
            committedAtMs: committed, replayed: false, projectionEffect: folded.effect), changedSnapshot: folded.snapshot)
        let boundary = JournalMailboxBoundary.make(draft: draft, result: result, historical: false, pid: agentPID)
        seat.workspace.noteJournalProjectionForMailbox(folded.snapshot, boundary: boundary, panelID: seat.panel)
    }

    private func mail(_ seat: Seat, _ id: String) {
        _ = seat.workspace.deliverOrBufferMailboxStdin(surfaceId: seat.panel, envelopeId: id,
                                                       recipientName: "worker", block: "<c11-msg/>")
    }

    private func terminal(_ seat: Seat) throws -> TerminalPanel {
        try XCTUnwrap(seat.workspace.panels[seat.panel] as? TerminalPanel)
    }

    private func until(_ what: String, seconds: Double = 4, _ done: @MainActor () -> Bool,
                       file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(done(), what, file: file, line: line)
    }

    /// The seat is rung, and the ring ends with its line out and its Return withheld by a check that never saw
    /// the line.
    private func ringWhoseLineWasNotSeen(_ seat: Seat, _ id: String = "01MSTRANDEDLINE00000000001") {
        mail(seat, id)
        XCTAssertEqual(seat.rings, 1, "idle at an empty prompt: the doorbell rings")
        seat.workspace.endMailboxDoorbellRingUnseenForTesting(surfaceId: seat.panel)
        XCTAssertTrue(seat.rows.contains { $0.reason == "stranded" && $0.why == "return_cut" }, "\(seat.rows)")
        XCTAssertTrue(seat.ledger.withheldLine && seat.ledger.strandedPending)
    }

    /// The ticket's sequence: the line typed, its Return cut, the agent idle, and the line drawn only after
    /// c11 stopped looking for it. The looks keep coming on the held series, and the first one that reads
    /// exactly the line asks for its Return.
    func testALineDrawnLateIsAskedItsReturnByTheNextLook() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        ringWhoseLineWasNotSeen(seat)
        await until("two looks found the composer empty and a third was scheduled") { seat.rechecks.count >= 3 }
        XCTAssertEqual(seat.returns, 0, "nothing to press Return on yet")
        XCTAssertEqual(seat.wait, "stranded", "held as c11's own line, not as a draft and not as rung mail")
        XCTAssertEqual(Array(seat.rechecks.prefix(3)), [MailboxDoorbellSequence.shortRecheck, 5, 15])

        seat.draws(MailboxDoorbell.text)
        await until("a look read exactly the line and asked for its Return") { seat.returns >= 1 }
        XCTAssertEqual(seat.rings, 1, "the line is never typed a second time")
        XCTAssertFalse(seat.rows.contains { $0.reason == "draft" }, "c11's own line is never called a draft: \(seat.rows)")
        let longest = seat.rechecks.max() ?? 0
        XCTAssertLessThanOrEqual(longest, MailboxDoorbellSequence.draftRecheckInterval,
                                 "every look came on the held series, none parked behind once-per-idle: \(seat.rechecks)")
    }

    /// A line the agent had already drawn when the check gave up is asked its Return by the first look, half a
    /// second later.
    func testALineAlreadyDrawnIsAskedItsReturnByTheFirstLook() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        seat.rechecks = []
        mail(seat, "01MSTRANDEDSEEN00000000001")
        seat.draws(MailboxDoorbell.text)
        seat.workspace.endMailboxDoorbellRingUnseenForTesting(surfaceId: seat.panel)
        await until("the first look asked for the Return") { seat.returns >= 1 }
        XCTAssertEqual(seat.rechecks.first, MailboxDoorbellSequence.shortRecheck)
    }

    /// Anything the operator typed onto the line makes the composer theirs: no look asks for a Return.
    func testALinePlusOperatorTextIsNeverAskedAReturn() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        ringWhoseLineWasNotSeen(seat)
        seat.draws(MailboxDoorbell.text + " and see my note")
        let before = seat.reads
        await until("three looks read the composer") { seat.reads >= before + 3 }
        XCTAssertEqual(seat.returns, 0, "the operator's text is never submitted")
        XCTAssertEqual(seat.rings, 1, "and never typed over")
        // The same holds for a line they began to delete.
        seat.draws(String(MailboxDoorbell.text.dropLast(6)))
        let later = seat.reads
        await until("three more looks read the composer") { seat.reads >= later + 3 }
        XCTAssertEqual(seat.returns, 0)
    }

    /// The operator typed in the focused panel a moment ago, or a dialog is up: the line waits, under the
    /// hold's own name.
    func testTheQuietWindowAndADialogHoldTheReturn() async throws {
        let typing = try idleClaudeSeat()
        defer { withExtendedLifetime(typing.workspace) {} }
        mail(typing, "01MSTRANDEDQUIET0000000001")
        typing.draws(MailboxDoorbell.text)
        try terminal(typing).surface.lastOperatorKeyAt = Date()
        typing.workspace.endMailboxDoorbellRingUnseenForTesting(surfaceId: typing.panel)
        await until("the look waited out the operator") { typing.wait == "operator_active" }
        XCTAssertEqual(typing.returns, 0, "no Return inside the quiet window")

        let asked = try idleClaudeSeat()
        defer { withExtendedLifetime(asked.workspace) {} }
        mail(asked, "01MSTRANDEDDIALOG000000001")
        asked.screen = .dialog
        asked.workspace.endMailboxDoorbellRingUnseenForTesting(surfaceId: asked.panel)
        await until("the look held for the dialog") { asked.wait == "dialog" }
        let before = asked.reads
        await until("and looked again on the held series") { asked.reads >= before + 2 }
        XCTAssertEqual(asked.returns, 0, "no Return under a dialog")
        XCTAssertEqual(asked.wait, "dialog")
    }

    /// The operator typed in the panel after c11's line went out, then clicked away. The agent has drawn the
    /// line and not yet their keys. The panel is no longer focused, so only the stamps taken with the line can
    /// say so: the Return waits out their quiet window.
    func testOperatorKeysAfterTheLineHoldTheReturnInAPanelThatLostFocus() async throws {
        let seat = try idleClaudeSeat(focused: false)
        defer { withExtendedLifetime(seat.workspace) {} }
        ringWhoseLineWasNotSeen(seat)
        XCTAssertNotNil(seat.ledger.lineStamps, "the operator's stamps were taken with the line")
        try terminal(seat).surface.lastOperatorKeyAt = Date()
        seat.draws(MailboxDoorbell.text)
        await until("the look waited out the operator") { seat.wait == "operator_active" }
        let before = seat.rechecks.count
        await until("and looked again") { seat.rechecks.count >= before + 2 }
        XCTAssertEqual(seat.returns, 0, "no Return while their keys may be undrawn")

        // The same seat with nothing from the operator since the line is asked its Return at once.
        let untouched = try idleClaudeSeat(focused: false)
        defer { withExtendedLifetime(untouched.workspace) {} }
        try terminal(untouched).surface.lastOperatorKeyAt = Date()
        ringWhoseLineWasNotSeen(untouched)
        untouched.draws(MailboxDoorbell.text)
        await until("a look asked for the Return") { untouched.returns >= 1 }
    }

    /// Another writer's input went to the panel after c11's line. Its text may not be drawn yet, so a read of
    /// exactly the line is not believed until the panel has been quiet.
    func testAnotherWritersInputAfterTheLineHoldsTheReturn() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        ringWhoseLineWasNotSeen(seat)
        seat.others = 1
        seat.draws(MailboxDoorbell.text)
        let before = seat.reads
        await until("three looks read exactly the line") { seat.reads >= before + 3 }
        XCTAssertEqual(seat.returns, 0, "not while another writer's text may follow the line undrawn")
        XCTAssertEqual(seat.wait, "stranded")
        XCTAssertNotNil(seat.ledger.othersNote?.movedAt, "the look noted when it saw the other write")
    }

    /// New mail in the idle period that rang must not replace the looks at the line with the 5-minute re-ring.
    func testNewMailDoesNotParkTheLooksAtTheLine() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        ringWhoseLineWasNotSeen(seat)
        await until("a look found the composer empty") { seat.rechecks.count >= 2 }
        mail(seat, "01MSTRANDEDLINE00000000002")
        seat.draws(MailboxDoorbell.text)
        await until("a look read exactly the line and asked for its Return") { seat.returns >= 1 }
        XCTAssertEqual(seat.rings, 1)
        XCTAssertLessThanOrEqual(seat.rechecks.max() ?? 0, MailboxDoorbellSequence.draftRecheckInterval,
                                 "no look was put off to the 5-minute re-ring: \(seat.rechecks)")
    }
}

/// C11-751: Claude Code's question and plan dialogs as the doorbell's screen read sees them.
///
/// The screens under `Fixtures/claude-dialogs` are what Claude Code 2.1.355 drew at 100 x 32, taken with
/// `tmux capture-pane -e` and kept row for row with their styles. Each is replayed through `HCPaintScreen`,
/// which cuts the same cursor and bottom windows the live read takes, and classified by the same code.
enum ClaudeDialogScreens {
    struct Screen: Decodable {
        let file: String
        let cols: Int
        let rows: Int
        let cursor_x: Int
        let cursor_y: Int
    }

    private struct Manifest: Decodable { let screens: [Screen] }

    private static var folder: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/claude-dialogs")
    }

    static func paint(_ name: String) throws -> HCComposerPaint {
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: folder.appendingPathComponent("manifest.json")))
        let screen = try XCTUnwrap(manifest.screens.first { $0.file == name + ".screen" }, name)
        let text = try String(contentsOf: folder.appendingPathComponent(screen.file), encoding: .utf8)
        var rows: [Int: String] = [:]
        for (y, row) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() where !row.isEmpty {
            rows[y] = String(row)
        }
        return HCPaintScreenTests.paint(rows, cursor: (screen.cursor_y, screen.cursor_x), columns: screen.cols, rows: screen.rows)
    }

    static func read(_ name: String) throws -> HCComposerObservation {
        HCComposerObservation.classify(try paint(name), harness: "claude-code")
    }

    /// Every form of the two dialogs that was captured with the dialog on screen.
    static let dialogs = [
        "question-first-option", "question-free-text-focused", "question-free-text-line", "questions-tabs",
        "questions-multi-select", "questions-multi-select-line", "questions-review", "question-queued-line-above",
        "question-over-draft", "question-fullscreen", "plan-approval", "plan-approval-over-draft", "plan-exit",
    ]
}

final class ClaudeDialogScreenTests: XCTestCase {
    /// No form of an open question or plan dialog reads as a composer the doorbell may type into, or press
    /// Return in.
    func testEveryFormOfTheQuestionAndPlanDialogsReadsAsADialog() throws {
        for name in ClaudeDialogScreens.dialogs {
            let read = try ClaudeDialogScreens.read(name)
            XCTAssertEqual(read.state, .dialog, name)
            XCTAssertNil(read.composer, name)
        }
    }

    /// The composers around them keep reading as composers.
    func testTheComposersAroundADialogStillReadAsComposers() throws {
        XCTAssertEqual(try ClaudeDialogScreens.read("idle-empty-composer").state, .empty)
        XCTAssertEqual(try ClaudeDialogScreens.read("working-empty-composer").state, .empty)
        let typed = try ClaudeDialogScreens.read("working-line-in-composer")
        XCTAssertEqual(typed.state, .draft)
        XCTAssertEqual(typed.composer, MailboxDoorbell.text)
    }

    /// The form that was typed into: the dialog sits over the composer, and the composer holds exactly the
    /// doorbell line. Neither the ring's check before its Return nor the look that presses Return on a line
    /// already there may take it for c11's line at an idle prompt.
    func testADialogOverTheLineAdmitsNoReturn() throws {
        for name in ["question-over-draft", "plan-approval-over-draft"] {
            let read = try ClaudeDialogScreens.read(name)
            XCTAssertFalse(MailboxHeadlessPrompt.admitsReturn(read), name)
            XCTAssertFalse(MailboxHeadlessPrompt.admitsText(read), name)
            XCTAssertEqual(MailboxDoorbellRecovery.composer(state: read.state, text: read.composer), .dialog,
                           "\(name): c11 presses no clear key into it either")
        }
    }

    /// The dialog is named for what it is, so `fleet` and `input-state` say which one is up.
    func testTheDialogsAreNamed() throws {
        func kind(_ name: String) throws -> String? {
            let paint = try ClaudeDialogScreens.paint(name)
            let screen = try XCTUnwrap(HCPaintScreen.replay(paint.bytes, columns: Int(paint.grid.columns), rows: Int(paint.grid.rows)))
            let region = try XCTUnwrap(screen.promptRegion(harness: "claude-code"))
            return PromptInputClassifier.classify(region, harness: "claude-code").dialogKind
        }
        for name in ["question-first-option", "question-free-text-line", "questions-tabs", "questions-review",
                     "question-fullscreen"] {
            XCTAssertEqual(try kind(name), "question", name)
        }
        for name in ["plan-approval", "plan-approval-over-draft", "plan-exit"] {
            XCTAssertEqual(try kind(name), "plan", name)
        }
        // Its `Ask` header is above both windows: a dialog all the same, with no name.
        XCTAssertNil(try kind("question-over-draft"))
    }

    /// A chooser c11 already names keeps its name when it is drawn numbered, under a footer that ends in
    /// `esc to cancel`.
    func testANumberedTrustChooserKeepsItsName() throws {
        let paint = HCPaintScreenTests.paint([
            10: " Do you trust the files in this folder?",
            12: " ❯ 1. Yes, I trust this folder",
            13: "   2. No, exit",
            15: " Enter to confirm · Esc to cancel",
        ], cursor: (12, 1))
        let screen = try XCTUnwrap(HCPaintScreen.replay(paint.bytes, columns: 80, rows: 24))
        let region = try XCTUnwrap(screen.promptRegion(harness: "claude-code"))
        let classification = PromptInputClassifier.classify(region, harness: "claude-code")
        XCTAssertEqual(classification.state, .dialog)
        XCTAssertNil(classification.dialogKind)
        XCTAssertEqual(PromptInputClassifier.chooserKind(region, harness: "claude-code"), .trust)
    }

    /// A transcript that quotes a dialog's own words above a live composer is not a dialog: the footer must be
    /// the last thing on screen, and the hint must sit directly above the composer's rule.
    func testQuotedDialogTextAboveALiveComposerIsNotADialog() {
        let rule = String(repeating: "─", count: 80)
        let quoted: [Int: String] = [
            2: "⏺ The dialog prints these rows:",
            3: "    1. Apple",
            4: "    2. Pear",
            5: "  Send or clear your message to answer · ctrl+s to stash",
            6: "  ↑/↓ to navigate · enter to select · esc to cancel",
            8: "✻ Cogitated for 2s",
        ]
        for composer in ["", "status check"] {
            var rows = quoted
            rows[19] = rule
            rows[20] = HCPaintScreenTests.claudePrompt + composer
            rows[21] = rule
            rows[22] = "  ⏵⏵ auto mode on (shift+tab to cycle)"
            let read = HCComposerObservation.classify(
                HCPaintScreenTests.paint(rows, cursor: (20, 2 + composer.count)), harness: "claude-code")
            XCTAssertEqual(read.state, composer.isEmpty ? .empty : .draft)
        }
    }
}

/// C11-751: a dialog the journal holds open, as the ring decision and the journal read it. No PTY and no
/// Workspace.
final class MailboxOpenDialogTests: XCTestCase {
    private func input(prompt: PromptInputState? = .empty) -> MailboxDoorbell.Input {
        var input = MailboxDoorbell.Input()
        input.unreadIds = ["a"]
        input.prompt = prompt
        input.journalAsk = true
        return input
    }

    /// The rule. An open question, plan review or permission prompt holds the ring whatever the composer reads
    /// as, and no screen is read to decide it.
    func testAnOpenDialogHoldsTheRingWhateverTheScreenShows() {
        for prompt in [PromptInputState.empty, .suggestion, .draft, .dialog, .unknown, nil] {
            XCTAssertEqual(MailboxDoorbell.decide(input(prompt: prompt)), .skip(reason: "dialog"),
                           String(describing: prompt))
        }
        XCTAssertFalse(MailboxDoorbell.needsPrompt(input(prompt: nil)), "the hold needs no screen read")
        var answered = input()
        answered.journalAsk = false
        XCTAssertEqual(MailboxDoorbell.decide(answered), .ring, "the same seat with no dialog open is rung")
        // A native route types nothing, and mail a ring already covered asks for no ring.
        var native = input(prompt: nil)
        native.nativeRoute = true
        XCTAssertEqual(MailboxDoorbell.decide(native), .ring)
        var covered = input()
        covered.coveredIds = ["a"]
        XCTAssertEqual(MailboxDoorbell.decide(covered), .skip(reason: "already_covered"))
        // A paused panel keeps its own name: nothing can be typed there at all.
        var paused = input()
        paused.inputPaused = true
        XCTAssertEqual(MailboxDoorbell.decide(paused), .skip(reason: MailboxDoorbellRecovery.pausedHold))
    }

    /// c11's own line, read back whole, gets no Return while a dialog is open, and is held under the dialog's
    /// name: looked at again, not parked behind once-per-idle.
    func testALineAlreadyInTheComposerGetsNoReturnWhileADialogIsOpen() {
        var line = input(prompt: .draft)
        line.rungThisEpoch = true
        line.strandedPending = true
        XCTAssertFalse(MailboxDoorbellSequence.submitsStranded(line, composer: .matches))
        XCTAssertEqual(MailboxDoorbellSequence.look(line, composer: .matches, busyExhausted: false),
                       .decide(.skip(reason: "dialog")))
        line.journalAsk = false
        XCTAssertTrue(MailboxDoorbellSequence.submitsStranded(line, composer: .matches), "the same line with no dialog open")
    }

    /// c11 undoes its own line with a clear key only at a plain composer. With a dialog open by the journal's
    /// word that key is not pressed, even when the screen reads exactly the line.
    func testNoClearKeyIsPressedWhileADialogIsOpen() {
        let line = MailboxDoorbellRecovery.composer(state: .draft, text: MailboxDoorbell.text)
        XCTAssertEqual(line, .line)
        XCTAssertNil(MailboxDoorbellRecovery.stop(for: .init(composer: MailboxDoorbellRecovery.composer(line, askOpen: false))))
        XCTAssertEqual(MailboxDoorbellRecovery.stop(for: .init(composer: MailboxDoorbellRecovery.composer(line, askOpen: true))),
                       .dialog)
    }

    /// A turn stopped on a dialog is held under the dialog's name, not as a turn in progress. Whether the agent
    /// owns the terminal still comes first.
    func testAClosedGateNamesTheDialog() {
        let state = MailboxStdinBufferStore()
        let surface = UUID()
        let now = Date()
        state.buffer.noteAgentTurn(surfaceId: surface, atPrompt: false, at: now)
        var gate = MailboxStdinDelivery.Gate(ownsTerminal: true, journalTurnOpen: true, journalAskOpen: true, now: now)
        XCTAssertEqual(MailboxStdinDelivery.closedGateReason(state: state, surfaceId: surface, gate: gate), "dialog")
        XCTAssertNil(MailboxStdinDelivery.gateHold(state: state, surfaceId: surface, gate: gate, journalSince: now))
        gate.journalAskOpen = false
        XCTAssertEqual(MailboxStdinDelivery.closedGateReason(state: state, surfaceId: surface, gate: gate), "gate_closed")
        XCTAssertEqual(MailboxStdinDelivery.gateHold(state: state, surfaceId: surface, gate: gate, journalSince: now)?.code,
                       "journal_turn")
        gate.journalAskOpen = true
        gate.ownsTerminal = false
        XCTAssertEqual(MailboxStdinDelivery.closedGateReason(state: state, surfaceId: surface, gate: gate),
                       "agent_not_foreground")
    }

    /// Only a live journal row holds: a restored one says nothing about the dialog on screen now.
    func testOnlyALiveBlockedJournalIsAnOpenDialog() throws {
        let asked = try XCTUnwrap(JournalTestData.fold(nil, JournalTestData.draft(.questionRequested), seq: 1).snapshot)
        XCTAssertTrue(MailboxStdinDelivery.journalAskOpen(asked))
        XCTAssertFalse(MailboxStdinDelivery.journalAskOpen(JournalReplayPolicy.restored(asked)))
        let working = try XCTUnwrap(JournalTestData.fold(nil, JournalTestData.draft(.turnStarted), seq: 1).snapshot)
        XCTAssertFalse(MailboxStdinDelivery.journalAskOpen(working))
        XCTAssertFalse(MailboxStdinDelivery.journalAskOpen(nil))
    }

    // MARK: The journal

    private func hook(_ kind: JournalKind, turn: String?, at: Int64, request: String? = nil,
                      native: String? = nil) -> JournalDraft {
        var draft = JournalTestData.draft(kind, at: at)
        draft.turnID = turn
        draft.requestID = request
        if kind == .stateChanged { draft.signal = .toolActivity }
        if kind == .attentionResolved { draft.resolution = .resumed; draft.nativeEvent = "PostToolUse" }
        if let native { draft.nativeEvent = native }
        return draft
    }

    private final class Journal {
        var snapshot: JournalSnapshot?
        var seq: Int64 = 0
        @discardableResult
        func fold(_ draft: JournalDraft, historical: Bool = false) -> JournalFoldResult {
            seq += 1
            let result = JournalTestData.fold(snapshot, draft, seq: seq,
                context: JournalContext(eligible: true, historical: historical, verifiedNativeClock: true))
            snapshot = result.snapshot
            return result
        }
    }

    /// A panel whose first turn (`a`) ended at 1400.
    private func endedTurn() -> Journal {
        let journal = Journal()
        journal.fold(hook(.turnStarted, turn: "a", at: 1_000))
        journal.fold(hook(.turnCompleted, turn: "a", at: 1_400))
        return journal
    }

    /// The hook sequence Claude Code 2.1.355 sends for a message queued while it works: the message's
    /// `UserPromptSubmit` under the running turn's id, that turn's `Stop`, then the queued turn's hooks under a
    /// new id with no `UserPromptSubmit`. The journal must see the question that turn asks, keep it through
    /// Claude's own Notification for the same dialog, and end it with its answer.
    func testTheJournalSeesAQuestionAskedInAQueuedMessagesTurn() {
        let journal = Journal()
        journal.fold(hook(.turnStarted, turn: "a", at: 1_000))
        XCTAssertEqual(journal.fold(hook(.turnStarted, turn: "a", at: 1_200)).effect, .duplicateEvidence,
                       "the queued message's own hook, under the running turn's id")
        journal.fold(hook(.turnCompleted, turn: "a", at: 1_400))
        XCTAssertEqual(journal.snapshot?.phase, .idle)

        let asked = journal.fold(hook(.questionRequested, turn: "b", at: 1_500, request: "toolu_q"))
        XCTAssertEqual(asked.effect, .applied)
        XCTAssertEqual(journal.snapshot?.phase, .blocked)
        XCTAssertEqual(journal.snapshot?.reason, .question)
        XCTAssertEqual(journal.snapshot?.turnID, "b")
        XCTAssertTrue(MailboxStdinDelivery.journalAskOpen(journal.snapshot))

        // Six seconds on, Claude's Notification for the same dialog: no request id of its own.
        journal.fold(hook(.approvalRequested, turn: "b", at: 7_500, native: "Notification"))
        XCTAssertEqual(journal.snapshot?.reason, .question, "the question is still the question")
        XCTAssertEqual(journal.snapshot?.requestID, "toolu_q")

        journal.fold(hook(.attentionResolved, turn: "b", at: 9_000, request: "toolu_q"))
        XCTAssertEqual(journal.snapshot?.phase, .working, "its answer ends it")
        XCTAssertFalse(MailboxStdinDelivery.journalAskOpen(journal.snapshot))
        journal.fold(hook(.turnCompleted, turn: "b", at: 9_500))
        XCTAssertEqual(journal.snapshot?.phase, .idle)
    }

    /// Tool activity, and a turn end, under a prompt id the journal does not hold start that turn too. A
    /// plan review and a permission prompt hold as the question does.
    func testAHookUnderANewPromptIdStartsTheTurnItBelongsTo() {
        let tool = endedTurn()
        let started = tool.fold(hook(.stateChanged, turn: "b", at: 1_500))
        XCTAssertEqual(started.effect, .applied)
        XCTAssertEqual(started.reason, ClaudeSelfStartedTurn.reason)
        XCTAssertEqual(tool.snapshot?.phase, .working)
        XCTAssertTrue(MailboxStdinDelivery.journalTurnOpen(tool.snapshot))
        tool.fold(hook(.turnCompleted, turn: "b", at: 2_000))
        XCTAssertEqual(tool.snapshot?.phase, .idle)

        // A queued turn that used no tool: its `Stop` is all the journal hears of it.
        let text = endedTurn()
        XCTAssertEqual(text.fold(hook(.turnCompleted, turn: "b", at: 1_500)).effect, .applied)
        XCTAssertEqual(text.snapshot?.phase, .idle)
        XCTAssertEqual(text.snapshot?.turnID, "b")

        let plan = endedTurn()
        plan.fold(hook(.planReviewRequested, turn: "b", at: 1_500, request: "toolu_p"))
        XCTAssertTrue(MailboxStdinDelivery.journalAskOpen(plan.snapshot))
        // A permission prompt holds as a turn in progress: no hook reports its answer, so the journal cannot
        // say when its dialog closed, and it must not go on being called a dialog once the tool runs.
        let approval = endedTurn()
        approval.fold(hook(.approvalRequested, turn: "b", at: 1_500, request: "toolu_p"))
        XCTAssertEqual(approval.snapshot?.phase, .blocked)
        XCTAssertTrue(MailboxStdinDelivery.journalTurnOpen(approval.snapshot))
        XCTAssertFalse(MailboxStdinDelivery.journalAskOpen(approval.snapshot))

        // A question the operator declined fires no hook. The queued turn that follows it is a new turn, and
        // the panel stops reading as waiting on the old question.
        let declined = endedTurn()
        declined.fold(hook(.turnStarted, turn: "b", at: 1_500))
        declined.fold(hook(.questionRequested, turn: "b", at: 1_600, request: "toolu_q"))
        declined.fold(hook(.stateChanged, turn: "c", at: 5_000))
        XCTAssertEqual(declined.snapshot?.phase, .working)
        XCTAssertNil(declined.snapshot?.requestID)
    }

    /// A hook of a turn the journal has moved on from starts nothing, however late its own process stamped
    /// it: neither while the next turn runs (it would take that turn over and drop its open question) nor
    /// after it ended (it would leave the panel reading as working for good).
    func testAHookOfATurnTheJournalHasLeftStartsNothing() {
        let journal = endedTurn()
        journal.fold(hook(.turnStarted, turn: "b", at: 1_500))
        journal.fold(hook(.questionRequested, turn: "b", at: 1_600, request: "toolu_q"))
        XCTAssertEqual(journal.fold(hook(.stateChanged, turn: "a", at: 1_700)).reason, "different_turn")
        XCTAssertEqual(journal.snapshot?.requestID, "toolu_q", "the running turn keeps its question")
        journal.fold(hook(.attentionResolved, turn: "b", at: 1_800, request: "toolu_q"))
        journal.fold(hook(.turnCompleted, turn: "b", at: 1_900))
        XCTAssertEqual(journal.fold(hook(.stateChanged, turn: "a", at: 2_000)).reason, "different_turn")
        XCTAssertEqual(journal.snapshot?.phase, .idle)
        XCTAssertEqual(journal.snapshot?.pastTurnIDs, ["a"])
        // The memory is bounded.
        for index in 0..<40 { journal.fold(hook(.turnStarted, turn: "t\(index)", at: 3_000 + Int64(index))) }
        XCTAssertEqual(journal.snapshot?.pastTurnIDs?.count, ClaudeSelfStartedTurn.rememberedTurns)
    }

    /// The answer's own hook can be lost. The turn's end then shows the dialog is gone: Claude cannot end a
    /// turn with its own question or plan dialog open. Without this the panel read as waiting on the dialog,
    /// and its mail was held, until the next prompt.
    func testTheTurnsEndEndsAQuestionWhoseAnswerHookWasLost() {
        for kind in [JournalKind.questionRequested, .planReviewRequested] {
            let journal = endedTurn()
            journal.fold(hook(.turnStarted, turn: "b", at: 1_500))
            journal.fold(hook(kind, turn: "b", at: 1_600, request: "toolu_q"))
            journal.fold(hook(.approvalRequested, turn: "b", at: 7_600, native: "Notification"))
            XCTAssertTrue(MailboxStdinDelivery.journalAskOpen(journal.snapshot), "\(kind)")
            XCTAssertEqual(journal.fold(hook(.turnCompleted, turn: "c", at: 8_000)).effect, .applied,
                           "a turn end under another id is the next turn's, and starts and ends it")
            let other = endedTurn()
            other.fold(hook(.turnStarted, turn: "b", at: 1_500))
            other.fold(hook(kind, turn: "b", at: 1_600, request: "toolu_q"))
            other.fold(hook(.approvalRequested, turn: "b", at: 7_600, native: "Notification"))
            XCTAssertEqual(other.fold(hook(.turnCompleted, turn: "b", at: 9_000)).effect, .applied, "\(kind)")
            XCTAssertEqual(other.snapshot?.phase, .idle)
            XCTAssertNil(other.snapshot?.requestID)
            XCTAssertFalse(MailboxStdinDelivery.journalAskOpen(other.snapshot))
        }
    }

    /// A prompt sent while a turn runs is queued: its hook arrives under the running turn's id. The journal
    /// marks when, the mark outlives the turn's end (where the mailbox reads it), and the next turn start
    /// ends it.
    func testAPromptQueuedInATurnIsMarkedUntilTheNextTurnStarts() {
        let journal = Journal()
        journal.fold(hook(.turnStarted, turn: "a", at: 1_000))
        XCTAssertNil(ClaudeQueuedPrompt.queuedAt(journal.snapshot))
        journal.fold(hook(.turnStarted, turn: "a", at: 1_200))
        XCTAssertEqual(ClaudeQueuedPrompt.queuedAt(journal.snapshot), Date(timeIntervalSince1970: 1.2))
        let stop = hook(.turnCompleted, turn: "a", at: 1_400)
        let ended = journal.fold(stop)
        XCTAssertEqual(ClaudeQueuedPrompt.queuedAt(journal.snapshot), Date(timeIntervalSince1970: 1.2))
        let result = JournalAppendResult(receipt: JournalReceipt(eventID: stop.eventID, sequence: 3, committedAtMs: 1_401,
            replayed: false, projectionEffect: ended.effect), changedSnapshot: ended.snapshot)
        XCTAssertEqual(JournalMailboxBoundary.make(draft: stop, result: result, historical: false, pid: 1)?.queuedPromptAt,
                       Date(timeIntervalSince1970: 1.2), "the turn's end says a prompt was queued in it")
        // The queued prompt's own turn, which Claude starts with no hook: its first tool call ends the mark.
        let own = Journal()
        own.snapshot = journal.snapshot
        own.seq = journal.seq
        own.fold(hook(.stateChanged, turn: "b", at: 1_500))
        XCTAssertNil(ClaudeQueuedPrompt.queuedAt(own.snapshot))
        // So does an ordinary turn start.
        journal.fold(hook(.turnStarted, turn: "c", at: 2_000))
        XCTAssertNil(ClaudeQueuedPrompt.queuedAt(journal.snapshot))
        // A turn with no prompt queued in it ends as an ordinary idle edge.
        let plain = hook(.turnCompleted, turn: "c", at: 2_500)
        let plainEnd = journal.fold(plain)
        let plainResult = JournalAppendResult(receipt: JournalReceipt(eventID: plain.eventID, sequence: 9,
            committedAtMs: 2_501, replayed: false, projectionEffect: plainEnd.effect), changedSnapshot: plainEnd.snapshot)
        XCTAssertNil(JournalMailboxBoundary.make(draft: plain, result: plainResult, historical: false, pid: 1)?.queuedPromptAt)
    }

    /// The turn clock after a turn that had a prompt queued in it ends. Closed for the settle time from the
    /// end (and for the decay window from when the prompt was queued), then unknown: never open, so a ring
    /// always needs a screen that shows the agent idle. hc's idle does not open it. The agent's next turn
    /// edge ends it.
    func testAfterATurnWithAQueuedPromptTheGateIsNeverOpenOnThatEndsWord() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        let start = Date(timeIntervalSince1970: 10_000)
        func gate(_ at: Date) -> MailboxStdinBuffer.PromptGate {
            buffer.promptGate(surfaceId: panel, isAgentKind: true, agentOwnsTerminal: true, journalTurnOpen: false, now: at)
        }
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: start)
        // A prompt queued early in a five-minute turn: its decay window is long over when the turn ends.
        let end = start.addingTimeInterval(300)
        buffer.noteTurnEndedWithQueuedPrompt(surfaceId: panel, queuedAt: start.addingTimeInterval(10), endedAt: end)
        XCTAssertEqual(gate(end), .closed, "the turn's end is not rung on")
        XCTAssertEqual(buffer.workingDecayDeadline(surfaceId: panel), end.addingTimeInterval(MailboxStdinBuffer.queuedTurnSettle))
        XCTAssertEqual(gate(end.addingTimeInterval(9)), .closed)
        XCTAssertEqual(gate(end.addingTimeInterval(11)), .unknown, "then only an idle screen is rung")
        XCTAssertNotEqual(buffer.ringEpoch(surfaceId: panel),
                          MailboxDoorbell.promptEpoch(since: start, atPrompt: false), "a new ring period")
        // hc reports idle at every turn's end, and again later.
        XCTAssertFalse(buffer.noteHCStatusEdge(surfaceId: panel, atPrompt: true, at: end.addingTimeInterval(1)))
        XCTAssertFalse(buffer.noteHCStatusEdge(surfaceId: panel, atPrompt: true, at: end.addingTimeInterval(60)))
        XCTAssertEqual(gate(end.addingTimeInterval(61)), .unknown)
        // A submit after the end holds as any submit does.
        buffer.noteSubmit(surfaceId: panel, at: end.addingTimeInterval(70))
        XCTAssertEqual(gate(end.addingTimeInterval(80)), .closed)
        XCTAssertEqual(gate(end.addingTimeInterval(70 + MailboxStdinBuffer.unsupportedWorkingDecay + 1)), .unknown)
        // The agent's own next edges say where it is again.
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: end.addingTimeInterval(300))
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: end.addingTimeInterval(400))
        XCTAssertEqual(gate(end.addingTimeInterval(401)), .open)
        XCTAssertNil(buffer.queuedTurnEnd(surfaceId: panel))

        // A prompt queued just before the end: the decay window from when it was queued is the longer one.
        var late = MailboxStdinBuffer()
        late.noteAgentTurn(surfaceId: panel, atPrompt: false, at: start)
        late.noteTurnEndedWithQueuedPrompt(surfaceId: panel, queuedAt: start.addingTimeInterval(295), endedAt: end)
        XCTAssertEqual(late.workingDecayDeadline(surfaceId: panel),
                       start.addingTimeInterval(295 + MailboxStdinBuffer.unsupportedWorkingDecay))
        // The state follows the panel to another workspace.
        let moved = late.takePanel(panel)
        var other = MailboxStdinBuffer()
        other.restorePanel(panel, state: moved)
        XCTAssertEqual(other.queuedTurnEnd(surfaceId: panel)?.endedAt, end)
    }

    /// Two prompts queued in one turn: the first turn Claude starts on its own takes one, and that turn's end
    /// is still not an idle edge. A failed turn carries the mark as a completed one does.
    func testEachQueuedPromptKeepsTheNextTurnsEndFromBeingAnIdleEdge() {
        func boundary(_ journal: Journal, _ draft: JournalDraft) -> JournalMailboxBoundary? {
            let folded = journal.fold(draft)
            let result = JournalAppendResult(receipt: JournalReceipt(eventID: draft.eventID, sequence: journal.seq,
                committedAtMs: draft.emittedAtMs + 1, replayed: false, projectionEffect: folded.effect),
                changedSnapshot: folded.snapshot)
            return JournalMailboxBoundary.make(draft: draft, result: result, historical: false, pid: 1)
        }
        let journal = Journal()
        journal.fold(hook(.turnStarted, turn: "a", at: 1_000))
        journal.fold(hook(.turnStarted, turn: "a", at: 1_100))
        journal.fold(hook(.turnStarted, turn: "a", at: 1_200))
        XCTAssertNotNil(boundary(journal, hook(.turnCompleted, turn: "a", at: 1_400))?.queuedPromptAt)
        journal.fold(hook(.stateChanged, turn: "b", at: 1_500))
        XCTAssertNotNil(boundary(journal, hook(.turnCompleted, turn: "b", at: 1_600))?.queuedPromptAt,
                        "a second queued prompt is still to run")
        journal.fold(hook(.stateChanged, turn: "c", at: 1_700))
        let last = boundary(journal, hook(.turnCompleted, turn: "c", at: 1_800))
        XCTAssertNotNil(last)
        XCTAssertNil(last?.queuedPromptAt, "both have run: an ordinary idle edge")

        let failed = Journal()
        failed.fold(hook(.turnStarted, turn: "a", at: 1_000))
        failed.fold(hook(.turnStarted, turn: "a", at: 1_100))
        var failure = hook(.errorReported, turn: "a", at: 1_400, native: "StopFailure")
        failure.reasonCode = .sessionFailure
        XCTAssertNotNil(boundary(failed, failure)?.queuedPromptAt)
    }

    /// What must not start a turn: a hook emitted before the newest event the journal holds, a hook with no
    /// prompt id (a subagent's, as `ClaudeHookMapping` maps it), and anything drained from the spool.
    func testALateHookASubagentsHookAndADrainedHookStartNoTurn() {
        let late = endedTurn()
        XCTAssertEqual(late.fold(hook(.stateChanged, turn: "z", at: 1_300)).reason, "different_turn")
        XCTAssertEqual(late.fold(hook(.questionRequested, turn: "z", at: 1_400, request: "toolu_q")).reason, "different_turn")
        XCTAssertEqual(late.snapshot?.phase, .idle)

        let subagent = endedTurn()
        XCTAssertEqual(subagent.fold(hook(.stateChanged, turn: nil, at: 1_500)).reason, "tool_cannot_start_turn")
        XCTAssertEqual(subagent.snapshot?.phase, .idle)

        let drained = endedTurn()
        XCTAssertEqual(drained.fold(hook(.stateChanged, turn: "b", at: 1_500), historical: true).effect, .stale)
        XCTAssertEqual(drained.snapshot?.phase, .idle)
    }

    /// A subagent's tool hooks carry `agent_id` and the prompt id of the turn that launched it, also after that
    /// turn has ended. That id is not the agent's own turn.
    func testASubagentsHookCarriesNoTurnId() throws {
        let own: [String: Any] = ["session_id": "s1", "prompt_id": "p1", "tool_name": "Bash", "tool_use_id": "toolu_1"]
        XCTAssertEqual(ClaudeHookMapping.map(subcommand: "pre-tool-use", object: own)?.turnID, "p1")
        var child = own
        child["agent_id"] = "aacef48baedcb434c"
        child["agent_type"] = "general-purpose"
        for subcommand in ["pre-tool-use", "post-tool-use"] {
            let draft = try XCTUnwrap(ClaudeHookMapping.map(subcommand: subcommand, object: child))
            XCTAssertNil(draft.turnID, subcommand)
            XCTAssertFalse(draft.isChild, "still the panel's own session, as before")
        }
    }
}

// MARK: - C11-751: an open question or plan dialog, at a real seat

/// The hook sequences are the ones Claude Code 2.1.355 sent in a recorded session; each runs through the hook
/// mapping, the journal's reducer and its projection to the mailbox, as a live hook does.
extension MailboxStrandedLineTests {
    /// One Claude hook with its payload. Unlike `hook`, a hook the journal does not apply is not a failure:
    /// which hooks it applies is what these tests are about.
    @discardableResult
    private func claudeHook(_ seat: Seat, _ subcommand: String, _ payload: [String: Any],
                            secondsAgo: Double = 0) throws -> JournalFoldResult {
        var object = payload
        object["session_id"] = "claude-session"
        var draft = try XCTUnwrap(ClaudeHookMapping.map(subcommand: subcommand, object: object), subcommand)
        // Strictly after the last hook, as hooks fired one after another are.
        seat.seq += 1
        draft.emittedAtMs = Int64((Date().timeIntervalSince1970 - secondsAgo) * 1000) + seat.seq
        draft.panelID = seat.panel
        draft.workspaceID = seat.workspace.id
        let committed = draft.emittedAtMs + 1
        let folded = JournalReducer.fold(previous: seat.journal, draft: draft, sequence: seat.seq, committedAtMs: committed,
                                         tick: UInt64(seat.seq), instanceID: instance,
                                         context: JournalContext(eligible: true))
        guard folded.snapshot != seat.journal else { return folded }
        seat.journal = folded.snapshot
        let result = JournalAppendResult(receipt: JournalReceipt(eventID: draft.eventID, sequence: seat.seq,
            committedAtMs: committed, replayed: false, projectionEffect: folded.effect), changedSnapshot: folded.snapshot)
        let boundary = JournalMailboxBoundary.make(draft: draft, result: result, historical: false, pid: agentPID)
        seat.workspace.noteJournalProjectionForMailbox(folded.snapshot, boundary: boundary, panelID: seat.panel)
        return folded
    }

    private func ask(_ prompt: String, _ request: String = "toolu_ask") -> [String: Any] {
        ["prompt_id": prompt, "tool_name": "AskUserQuestion", "tool_use_id": request]
    }

    /// A message queued while Claude worked: its own hook under the running turn's id, then that turn's end.
    /// The turn it starts sends no `UserPromptSubmit`.
    private func queueAMessageAndEndTheTurn(_ seat: Seat) throws {
        try claudeHook(seat, "prompt-submit", ["prompt_id": "p2"])
        try claudeHook(seat, "prompt-submit", ["prompt_id": "p2"])
        try claudeHook(seat, "stop", ["prompt_id": "p2"])
    }

    /// The ticket's seat. A queued message's turn asks a question; the composer under it reads as empty, as a
    /// working agent's does. Mail holds as `dialog` on the journal's word, with no screen read, through the
    /// answer, and rings at the turn's end.
    func testAQuestionAskedInAQueuedMessagesTurnHoldsTheMail() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        try queueAMessageAndEndTheTurn(seat)
        try claudeHook(seat, "pre-tool-use", ask("p3"))
        seat.screen = .empty
        mail(seat, "01MOPENDIALOG0000000000001")
        XCTAssertEqual(seat.rings, 0, "nothing is typed into an agent with a question open")
        XCTAssertEqual(seat.wait, "dialog")
        XCTAssertTrue(seat.rows.contains { $0.reason == "dialog" }, "\(seat.rows)")
        XCTAssertEqual(seat.reads, 0, "held on the journal's word: no screen was read")

        try claudeHook(seat, "post-tool-use", ask("p3"))
        XCTAssertEqual(seat.rings, 0, "answered, and the turn goes on")
        XCTAssertEqual(seat.wait, "journal_turn", "the hold is named for what holds the mail now")
        try claudeHook(seat, "stop", ["prompt_id": "p3"])
        XCTAssertEqual(seat.rings, 1, "the turn's end rings the mail")
    }

    /// Mail is already waiting when a turn with a message queued in it ends. Claude goes straight on to the
    /// queued message, with no hook until its first tool call, so that turn's end is not rung on: the
    /// composer there is a working agent's. The mail holds through the queued turn's question and rings at
    /// its end.
    func testTheEndOfATurnWithAMessageQueuedInItIsNotRungOn() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        try claudeHook(seat, "prompt-submit", ["prompt_id": "p2"])
        mail(seat, "01MOPENDIALOG0000000000004")
        XCTAssertEqual(seat.wait, "journal_turn")
        try claudeHook(seat, "prompt-submit", ["prompt_id": "p2"])
        seat.screen = .empty
        try claudeHook(seat, "stop", ["prompt_id": "p2"])
        XCTAssertEqual(seat.rings, 0, "the queued message's turn has begun; nothing is typed into it")
        XCTAssertEqual(seat.wait, "working_edge")
        try claudeHook(seat, "pre-tool-use", ask("p3"))
        XCTAssertEqual(seat.wait, "dialog")
        try claudeHook(seat, "post-tool-use", ask("p3"))
        try claudeHook(seat, "stop", ["prompt_id": "p3"])
        XCTAssertEqual(seat.rings, 1, "the queued turn's own end is an ordinary idle edge")
    }

    /// The other thing Claude does with a queued message: hand it to the running turn, which then ends with
    /// the agent idle and no further hook. Once the queued message is older than the decay window the mail
    /// rings, but only on a screen that shows the agent idle.
    func testAQueuedMessageTheRunningTurnTookStillLetsMailRingOnAnIdleScreen() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        var screen = MailboxIdleScreen.Verdict.liveTurn
        seat.workspace.mailboxDoorbellIdleScreenForTesting = { _ in screen }
        try claudeHook(seat, "prompt-submit", ["prompt_id": "p2"], secondsAgo: 300)
        try claudeHook(seat, "prompt-submit", ["prompt_id": "p2"], secondsAgo: 290)
        try claudeHook(seat, "stop", ["prompt_id": "p2"], secondsAgo: 30)
        XCTAssertEqual(seat.workspace.mailboxDoorbellGateState(surfaceId: seat.panel)?.promptGate, .unknown,
                       "not at its prompt on the journal's word: a queued message may have started a turn")
        // hc reports idle at every turn's end. That is no evidence here either.
        seat.workspace.noteHCLocalMailbox(panelId: seat.panel, record: HCTerminalRecord(
            key: key, state: .running, machineAvailability: .local, pid: 4242,
            foreground: HCForeground(pid: agentPID, name: "claude", argv: ["claude"]),
            status: "idle", statusTimestampMilliseconds: Int64(Date().timeIntervalSince1970 * 1000), turn: 3,
            tty: "/dev/ttys048"))
        XCTAssertEqual(seat.workspace.mailboxDoorbellGateState(surfaceId: seat.panel)?.promptGate, .unknown)
        seat.screen = .empty
        mail(seat, "01MOPENDIALOG0000000000005")
        XCTAssertEqual(seat.rings, 0, "the screen shows a live turn")
        XCTAssertEqual(seat.wait, MailboxIdleScreen.hold)
        screen = .idle
        seat.workspace.mailboxPanelGotScreen(surfaceId: seat.panel)
        await until("the idle screen was rung") { seat.rings == 1 }
    }

    /// The answer's own hook is lost after Claude's Notification for the dialog has fired. The turn's end
    /// still ends the hold: the agent is idle at its prompt and gets its mail.
    func testAQuestionWhoseAnswerHookWasLostRingsAtItsTurnsEnd() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        try claudeHook(seat, "prompt-submit", ["prompt_id": "p2"])
        try claudeHook(seat, "pre-tool-use", ask("p2"))
        try claudeHook(seat, "notification", ["prompt_id": "p2", "notification_type": "permission_prompt"])
        mail(seat, "01MOPENDIALOG0000000000006")
        XCTAssertEqual(seat.wait, "dialog")
        seat.screen = .empty
        try claudeHook(seat, "stop", ["prompt_id": "p2"])
        XCTAssertEqual(seat.journal?.phase, .idle)
        XCTAssertEqual(seat.rings, 1)
    }

    /// The same turn before it asks anything: its tool calls show an agent at work, not one idle at its prompt.
    func testAQueuedMessagesTurnIsATurnInProgress() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        try queueAMessageAndEndTheTurn(seat)
        try claudeHook(seat, "pre-tool-use", ["prompt_id": "p3", "tool_name": "Bash", "tool_use_id": "toolu_bash"])
        seat.screen = .empty
        mail(seat, "01MOPENDIALOG0000000000002")
        XCTAssertEqual(seat.rings, 0, "a working agent's composer reads empty; the journal is what holds the ring")
        XCTAssertEqual(seat.wait, "journal_turn")
        try claudeHook(seat, "stop", ["prompt_id": "p3"])
        XCTAssertEqual(seat.rings, 1)
    }

    /// Mail that was already waiting when the question opened: its hold is renamed at once, and a subagent
    /// still at work under the question (its hooks carry `agent_id`) neither ends the hold nor starts a turn.
    func testWaitingMailIsHeldAsADialogFromTheMomentTheQuestionOpens() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        try claudeHook(seat, "prompt-submit", ["prompt_id": "p2"])
        mail(seat, "01MOPENDIALOG0000000000003")
        XCTAssertEqual(seat.wait, "journal_turn")
        try claudeHook(seat, "pre-tool-use", ask("p2"))
        XCTAssertEqual(seat.wait, "dialog")
        // Claude's Notification for the same dialog, six seconds on, and a background subagent's tool call.
        try claudeHook(seat, "notification", ["prompt_id": "p2", "notification_type": "permission_prompt"])
        try claudeHook(seat, "pre-tool-use", ["prompt_id": "p1", "tool_name": "Bash", "tool_use_id": "toolu_sub",
                                              "agent_id": "aacef48baedcb434c", "agent_type": "general-purpose"])
        XCTAssertEqual(seat.wait, "dialog")
        XCTAssertEqual(seat.journal?.reason, .question)
        XCTAssertEqual(seat.rings, 0)
        try claudeHook(seat, "post-tool-use", ask("p2"))
        XCTAssertEqual(seat.wait, "journal_turn")
        try claudeHook(seat, "stop", ["prompt_id": "p2"])
        XCTAssertEqual(seat.rings, 1)
    }

    /// The second guard, from the captured screen. The line is out and its Return withheld; then a question
    /// opens over it, so the composer under the question holds exactly the line (`question-over-draft`). The
    /// journal has not heard of the question here. The looks that follow press no Return.
    func testADialogDrawnOverTheLineGetsNoReturn() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        ringWhoseLineWasNotSeen(seat)
        let over = try ClaudeDialogScreens.read("question-over-draft")
        seat.screen = over.state
        seat.composer = over.composer
        let before = seat.reads
        await until("three looks read the dialog over the line") { seat.reads >= before + 3 }
        XCTAssertEqual(seat.returns, 0, "a Return there goes to the question")
        XCTAssertEqual(seat.wait, "dialog")
    }

    /// The first guard on the same seat. The agent asks a question while c11's line still sits in its composer,
    /// hc's own status calls it idle (so the turn clock reads "at its prompt"), and the screen reads exactly
    /// the line at a composer, as it did before the screen read knew the dialog. The journal's open question
    /// alone holds the Return.
    func testTheJournalsOpenQuestionHoldsTheReturnWhateverTheScreenShows() async throws {
        let seat = try idleClaudeSeat()
        defer { withExtendedLifetime(seat.workspace) {} }
        ringWhoseLineWasNotSeen(seat)
        try claudeHook(seat, "prompt-submit", ["prompt_id": "p2"])
        try claudeHook(seat, "pre-tool-use", ask("p2"))
        seat.draws(MailboxDoorbell.text)
        let later = Int64(Date().timeIntervalSince1970 * 1000) + 60_000
        seat.workspace.noteHCLocalMailbox(panelId: seat.panel, record: HCTerminalRecord(
            key: key, state: .running, machineAvailability: .local, pid: 4242,
            foreground: HCForeground(pid: agentPID, name: "claude", argv: ["claude"]),
            status: "idle", statusTimestampMilliseconds: later, turn: 2, tty: "/dev/ttys048"))
        XCTAssertEqual(seat.workspace.mailboxDoorbellGateState(surfaceId: seat.panel)?.promptGate, .open,
                       "the turn clock alone would let the line's Return through")
        let before = seat.rechecks.count
        seat.workspace.mailboxPanelGotScreen(surfaceId: seat.panel)
        await until("the mail was looked at three more times") { seat.rechecks.count >= before + 3 }
        XCTAssertEqual(seat.returns, 0)
        XCTAssertEqual(seat.rings, 1, "and no second line is typed")
        XCTAssertEqual(seat.wait, "dialog")
    }
}
