import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

/// The doorbell queue. No PTY and no Workspace. The ring types one line
/// elsewhere; this buffer only remembers the turn and the unread ids.
final class MailboxStdinBufferTests: XCTestCase {

    private func entry(
        id: String = "01K3A2B7X8PQRTVWYZ0123456J",
        recipient: String = "watcher",
        block: String = "<c11-msg/>",
        at: Date = Date(timeIntervalSince1970: 1_000)
    ) -> MailboxStdinBuffer.Entry {
        MailboxStdinBuffer.Entry(
            id: id, recipientName: recipient, block: block, bufferedAt: at
        )
    }

    private func t(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: 1_000 + seconds)
    }

    private func open(_ buffer: inout MailboxStdinBuffer, _ panel: UUID, at: Date) {
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: at)
    }

    private func gate(
        _ buffer: MailboxStdinBuffer,
        _ panel: UUID,
        agent: Bool = true,
        owns: Bool = true,
        journalTurnOpen: Bool = false,
        at now: Date
    ) -> MailboxStdinBuffer.PromptGate {
        buffer.promptGate(surfaceId: panel, isAgentKind: agent, agentOwnsTerminal: owns,
                          journalTurnOpen: journalTurnOpen, now: now)
    }

    func testShellsAreNeverOpen() {
        var buffer = MailboxStdinBuffer()
        XCTAssertEqual(gate(buffer, UUID(), agent: false, at: t(0)), .closed)
        let panel = UUID()
        open(&buffer, panel, at: t(0))
        XCTAssertEqual(gate(buffer, panel, owns: false, at: t(0)), .closed)
        XCTAssertEqual(gate(buffer, panel, at: t(0)), .open)
    }

    func testOperatorKeyDoesNotCloseThePrompt() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        open(&buffer, panel, at: t(0))
        buffer.noteSubmit(surfaceId: panel, at: t(-1))
        XCTAssertEqual(gate(buffer, panel, at: t(0)), .open)
    }

    func testMidTurnStaysClosed() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: t(0))
        XCTAssertEqual(gate(buffer, panel, at: t(1)), .closed)
    }

    func testRelearnedSurvivingProcessKeepsItsWorkingTurn() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        let process = MailboxStdinBuffer.AgentProcess(pid: 123, startTime: 990_000_000)
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: t(0))
        XCTAssertTrue(buffer.relearnAgentProcess(surfaceId: panel, process: process))
        XCTAssertEqual(buffer.agentProcess(surfaceId: panel), process)
        XCTAssertEqual(gate(buffer, panel, at: t(1)), .closed)
        XCTAssertFalse(buffer.relearnAgentProcess(surfaceId: panel, process: process))
        XCTAssertEqual(gate(buffer, panel, at: t(2)), .closed)
    }

    func testRelearnedNewProcessRetiresOnlyOlderTurnEdges() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        buffer.noteAgentProcess(surfaceId: panel, process: .init(pid: 123, startTime: 990_000_000))
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: t(0))
        let replacement = MailboxStdinBuffer.AgentProcess(pid: 123, startTime: 1_001_000_000)
        XCTAssertTrue(buffer.relearnAgentProcess(surfaceId: panel, process: replacement))
        XCTAssertEqual(buffer.agentProcess(surfaceId: panel), replacement)
        XCTAssertEqual(gate(buffer, panel, at: t(2)), .unknown)
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: t(3))
        XCTAssertFalse(buffer.relearnAgentProcess(surfaceId: panel, process: replacement))
        XCTAssertEqual(gate(buffer, panel, at: t(4)), .closed)
    }

    func testRecoveryWithoutProcessBirthDoesNotAuthorizeMail() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        XCTAssertFalse(buffer.relearnAgentProcess(surfaceId: panel, process: .init(pid: 123, startTime: nil)))
        XCTAssertNil(buffer.agentProcess(surfaceId: panel))
    }

    // MARK: - C11-398: unknown, and working that nothing supports

    /// A restored or freshly attached agent has no turn edge. That is
    /// unknown, not closed: the ring may read the screen.
    func testNoEdgeSinceAttachIsUnknown() {
        let buffer = MailboxStdinBuffer()
        let panel = UUID()
        XCTAssertEqual(gate(buffer, panel, at: t(0)), .unknown)
        XCTAssertNil(buffer.workingDecayDeadline(surfaceId: panel))
        // Still only for an agent that owns its terminal.
        XCTAssertEqual(gate(buffer, panel, owns: false, at: t(0)), .closed)
        XCTAssertEqual(gate(buffer, panel, agent: false, at: t(0)), .closed)
    }

    /// A working edge holds the gate for the decay window, then reads as
    /// unknown. Exactly at the deadline it has decayed.
    func testUnsupportedWorkingDecaysToUnknown() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        XCTAssertEqual(MailboxStdinBuffer.unsupportedWorkingDecay, 120)
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: t(0))
        XCTAssertEqual(buffer.workingDecayDeadline(surfaceId: panel), t(120))
        XCTAssertEqual(gate(buffer, panel, at: t(119.9)), .closed)
        XCTAssertEqual(gate(buffer, panel, at: t(120)), .unknown)
        // A later submit restarts the window.
        buffer.noteSubmit(surfaceId: panel, at: t(100))
        XCTAssertEqual(buffer.workingDecayDeadline(surfaceId: panel), t(220))
        XCTAssertEqual(gate(buffer, panel, at: t(150)), .closed)
        XCTAssertEqual(gate(buffer, panel, at: t(220)), .unknown)
    }

    /// A Return into an agent with no turn edge (an empty submit, a slash
    /// command) holds the gate only for the window.
    func testSubmitIntoAnUnknownAgentHoldsOnlyForTheWindow() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        buffer.noteSubmit(surfaceId: panel, at: t(0))
        XCTAssertNil(buffer.agentTurn(surfaceId: panel))
        XCTAssertEqual(gate(buffer, panel, at: t(60)), .closed)
        XCTAssertEqual(gate(buffer, panel, at: t(120)), .unknown)
    }

    /// The journal says a turn is in progress: a long tool call that prints
    /// nothing never decays, and neither does an agent with no edge yet.
    func testLiveJournalTurnHoldsTheGateForAnyLength() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: t(0))
        XCTAssertEqual(gate(buffer, panel, journalTurnOpen: true, at: t(3_600)), .closed)
        XCTAssertEqual(gate(buffer, UUID(), journalTurnOpen: true, at: t(0)), .closed)
        // A reported prompt edge still opens it.
        open(&buffer, panel, at: t(3_601))
        XCTAssertEqual(gate(buffer, panel, journalTurnOpen: true, at: t(3_602)), .open)
    }

    /// The live journal phase is the turn signal. A restored row, an ended
    /// session, and an idle or unknown phase are not.
    func testJournalTurnOpenNeedsALiveWorkingOrBlockedPhase() {
        let owner = JournalOwner(panelID: UUID(), agentKind: "claude-code", sessionID: "fixture")
        var live = JournalSnapshot(owner: owner, workspaceID: nil, appInstanceID: UUID())
        live.connection = .live
        live.confirmation = .confirmed
        for (phase, open) in [(JournalPhase.working, true), (.blocked, true), (.idle, false), (.unknown, false), (.error, false)] {
            live.phase = phase
            XCTAssertEqual(MailboxStdinDelivery.journalTurnOpen(live), open, "\(phase)")
        }
        live.phase = .working
        XCTAssertFalse(MailboxStdinDelivery.journalTurnOpen(JournalReplayPolicy.restored(live)))
        XCTAssertFalse(MailboxStdinDelivery.journalTurnOpen(nil))
    }

    func testRecentCodexInterruptionSettlesBeforeDoorbell() {
        let owner = JournalOwner(panelID: UUID(), agentKind: "codex", sessionID: "fixture")
        var interrupted = JournalSnapshot(owner: owner, workspaceID: nil, appInstanceID: UUID())
        interrupted.connection = .live
        interrupted.confirmation = .confirmed
        interrupted.adapter = .codexTranscript
        interrupted.phase = .idle
        interrupted.turnOutcome = "interrupted"
        interrupted.observedAtMs = Int64(t(0).timeIntervalSince1970 * 1_000)

        XCTAssertTrue(MailboxStdinDelivery.journalInterruptionSettling(interrupted, now: t(0.5)))
        XCTAssertFalse(MailboxStdinDelivery.journalInterruptionSettling(interrupted, now: t(1)))
        interrupted.phase = .working
        XCTAssertFalse(MailboxStdinDelivery.journalInterruptionSettling(interrupted, now: t(0.5)))
        interrupted.phase = .idle
        XCTAssertFalse(MailboxStdinDelivery.journalInterruptionSettling(
            JournalReplayPolicy.restored(interrupted), now: t(0.5)
        ))
        interrupted.adapter = .grokTranscript
        XCTAssertFalse(MailboxStdinDelivery.journalInterruptionSettling(interrupted, now: t(0.5)))
    }

    /// An attach forgets the turn edges and submits from before it (the
    /// earlier process, and the Return that launched this one). A newer
    /// edge stays.
    func testAttachForgetsOlderEdgesOnly() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: t(0))
        buffer.noteSubmit(surfaceId: panel, at: t(1))
        buffer.noteAgentAttached(surfaceId: panel, at: t(2))
        XCTAssertNil(buffer.agentTurn(surfaceId: panel))
        XCTAssertNil(buffer.workingDecayDeadline(surfaceId: panel))
        XCTAssertEqual(gate(buffer, panel, at: t(2)), .unknown)

        buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: t(5))
        buffer.noteAgentAttached(surfaceId: panel, at: t(4))
        XCTAssertEqual(buffer.agentTurn(surfaceId: panel)?.since, t(5))
        XCTAssertEqual(gate(buffer, panel, at: t(6)), .closed)
    }

    /// Each attach is its own idle period. A ring in one unknown period
    /// (after a resume) does not hold the mail after a later `/clear`.
    func testEachAttachIsItsOwnRingEpoch() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        XCTAssertEqual(buffer.ringEpoch(surfaceId: panel), "none")
        buffer.noteAgentAttached(surfaceId: panel, at: Date(timeIntervalSince1970: 1.5))
        XCTAssertEqual(buffer.ringEpoch(surfaceId: panel), "1500|attach")
        buffer.noteAgentAttached(surfaceId: panel, at: Date(timeIntervalSince1970: 9))
        XCTAssertEqual(buffer.ringEpoch(surfaceId: panel), "9000|attach")
        var ledger = MailboxDoorbell.Ledger()
        ledger.beginAttempt(at: Date(timeIntervalSince1970: 2), epoch: "1500|attach")
        XCTAssertFalse(ledger.rung(in: buffer.ringEpoch(surfaceId: panel)))
        // A turn edge names the period again.
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: Date(timeIntervalSince1970: 10))
        XCTAssertEqual(buffer.ringEpoch(surfaceId: panel), "10000|prompt")
        buffer.forgetAgent(surfaceId: panel)
        XCTAssertEqual(buffer.ringEpoch(surfaceId: panel), "none")
    }

    func testQueueKeepsFifoAndIsolatesPanels() {
        var buffer = MailboxStdinBuffer()
        let a = UUID()
        let b = UUID()
        buffer.enqueue(surfaceId: a, entry: entry(id: "a0"))
        buffer.enqueue(surfaceId: a, entry: entry(id: "a1"))
        buffer.enqueue(surfaceId: b, entry: entry(id: "b0"))
        XCTAssertEqual(buffer.queuedEntries(surfaceId: a).map(\.id), ["a0", "a1"])
        XCTAssertEqual(buffer.takeQueue(surfaceId: a).map(\.id), ["a0", "a1"])
        XCTAssertEqual(buffer.pendingCount(surfaceId: a), 0)
        XCTAssertEqual(buffer.pendingCount(surfaceId: b), 1)
        XCTAssertTrue(buffer.takeQueue(surfaceId: UUID()).isEmpty)
    }

    func testCapEvictsOldest() {
        var buffer = MailboxStdinBuffer()
        let surface = UUID()
        var evictions: [String] = []
        for i in 0...MailboxStdinBuffer.perSurfaceCap {
            if let evicted = buffer.enqueue(surfaceId: surface, entry: entry(id: "id-\(i)")) {
                evictions.append(evicted.id)
            }
        }
        XCTAssertEqual(evictions, ["id-0"])
        XCTAssertEqual(buffer.pendingCount(surfaceId: surface), MailboxStdinBuffer.perSurfaceCap)
        XCTAssertEqual(buffer.queuedEntries(surfaceId: surface).first?.id, "id-1")
        XCTAssertNil(buffer.enqueue(surfaceId: UUID(), entry: entry(id: "solo")))
    }

    func testRemoveSurfaceAndRetainOnly() {
        var buffer = MailboxStdinBuffer()
        let keep = UUID()
        let drop = UUID()
        buffer.enqueue(surfaceId: keep, entry: entry(id: "k"))
        buffer.enqueue(surfaceId: drop, entry: entry(id: "d0"))
        buffer.enqueue(surfaceId: drop, entry: entry(id: "d1"))
        XCTAssertEqual(buffer.removeSurface(drop).map(\.id), ["d0", "d1"])
        XCTAssertEqual(buffer.pendingCount(surfaceId: drop), 0)
        buffer.enqueue(surfaceId: drop, entry: entry(id: "d2"))
        buffer.retainOnly(surfaceIds: [keep])
        XCTAssertEqual(buffer.pendingCount(surfaceId: keep), 1)
        XCTAssertEqual(buffer.pendingCount(surfaceId: drop), 0)
    }

    func testSubmitStartsATurnAndAStaleEdgeDoesNot() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        open(&buffer, panel, at: t(0))
        let since = buffer.agentTurn(surfaceId: panel)?.since
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: t(5))
        XCTAssertEqual(buffer.agentTurn(surfaceId: panel)?.since, since)
        buffer.noteSubmit(surfaceId: panel, at: t(2))
        XCTAssertEqual(buffer.agentTurn(surfaceId: panel)?.atPrompt, false)
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: t(1))
        XCTAssertEqual(buffer.agentTurn(surfaceId: panel)?.atPrompt, false)
        buffer.noteSubmit(surfaceId: panel, at: t(1))
        XCTAssertEqual(buffer.agentTurn(surfaceId: panel)?.since, t(2))
    }

    func testSubmitIntoAPlainShellDoesNotCreateATurn() {
        var buffer = MailboxStdinBuffer()
        let shell = UUID()
        buffer.noteSubmit(surfaceId: shell, at: t(1))
        XCTAssertNil(buffer.agentTurn(surfaceId: shell))
        XCTAssertEqual(gate(buffer, shell, agent: false, at: t(2)), .closed)
    }

    func testHeadlessAgentStaysClosedAndTheShellDropsTheQueue() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: t(0))
        XCTAssertTrue(buffer.isAgent(surfaceId: panel, isAgentKind: false))
        XCTAssertEqual(gate(buffer, panel, agent: false, at: t(1)), .closed)
        buffer.enqueue(surfaceId: panel, entry: entry(id: "m"))
        buffer.forgetAgent(surfaceId: panel)
        XCTAssertEqual(buffer.takeQueue(surfaceId: panel).map(\.id), ["m"])
        XCTAssertEqual(buffer.pendingCount(surfaceId: panel), 0)
    }

    func testTurnEdgeAloneMarksThePanelAsAnAgent() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        XCTAssertFalse(buffer.isAgent(surfaceId: panel, isAgentKind: false))
        open(&buffer, panel, at: t(0))
        XCTAssertTrue(buffer.isAgent(surfaceId: panel, isAgentKind: false))
    }

    /// Claude's Notification and AskUserQuestion hooks report idle with
    /// `--source=notification`: that drives the sidebar but is never a turn
    /// edge for the mailbox gate. Only a report carrying the interactive
    /// agent PID is a turn edge.
    func testReportSourceMappingFailsClosed() {
        XCTAssertEqual(TerminalController.reportedAgentLifecycleSource(["source": "notification", "pid": "4242"]), .inferred)
        XCTAssertEqual(TerminalController.reportedAgentLifecycleSource(["pid": "4242"]), .reported)
        XCTAssertEqual(TerminalController.reportedAgentPID(["pid": "4242"]), 4242)
        XCTAssertEqual(TerminalController.reportedAgentLifecycleSource(["source": "headless"]), .headless)
        XCTAssertEqual(TerminalController.reportedAgentLifecycleSource([:]), .headless)
        XCTAssertEqual(TerminalController.reportedAgentLifecycleSource(["tab": "x", "panel": "y"]), .headless)
        XCTAssertEqual(TerminalController.reportedAgentLifecycleSource(["pid": "1"]), .headless)
        XCTAssertEqual(TerminalController.reportedAgentLifecycleSource(["pid": "abc"]), .headless)
    }

    func testAgentProcessBookkeeping() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        buffer.noteAgentProcess(surfaceId: panel, process: .init(pid: 4242, startTime: 7))
        XCTAssertEqual(buffer.agentPid(surfaceId: panel), 4242)
        buffer.noteAgentProcess(surfaceId: panel, process: .init(pid: 4242, startTime: 9))
        XCTAssertEqual(buffer.agentProcess(surfaceId: panel)?.startTime, 7)
        buffer.forgetAgent(surfaceId: panel)
        XCTAssertNil(buffer.agentPid(surfaceId: panel))
        buffer.noteAgentProcess(surfaceId: panel, process: .init(pid: 4243, startTime: 8))
        buffer.removeSurface(panel)
        XCTAssertNil(buffer.agentPid(surfaceId: panel))
    }

    // MARK: - the agent must own the terminal

    private func procInfo(pgid: pid_t, fg: pid_t, tty: dev_t = 0x1000007, zombie: Bool = false,
                          start: UInt64 = 1_000_000)
        -> MailboxAgentForeground.ProcessTerminalInfo {
        .init(processGroup: pgid, terminalForegroundGroup: fg, terminalDevice: tty, isZombie: zombie,
              startTime: start)
    }

    private func owns(_ info: MailboxAgentForeground.ProcessTerminalInfo?, start: UInt64? = 1_000_000,
                      panel: dev_t? = 0x1000007, canonical: Bool? = false) -> Bool {
        MailboxAgentForeground.agentOwnsTerminal(
            info, expectedStartTime: start, panelTerminalDevice: panel, terminalIsCanonical: canonical
        )
    }

    func testAgentOwnsTerminalOnlyAsRawForegroundGroupOnPanelTTY() {
        XCTAssertTrue(owns(procInfo(pgid: 500, fg: 500)))
        XCTAssertFalse(owns(procInfo(pgid: 500, fg: 777)))
        XCTAssertFalse(owns(procInfo(pgid: 500, fg: 500, tty: 0x1000008)))
        XCTAssertFalse(owns(procInfo(pgid: 500, fg: 500, tty: -1)))
        XCTAssertFalse(owns(procInfo(pgid: 500, fg: 500, zombie: true)))
        XCTAssertFalse(owns(nil))
        XCTAssertFalse(MailboxAgentForeground.agentOwnsTerminal(process: nil, panelTTYName: "ttys001"))
    }

    func testCanonicalOrUnreadableTTYFailsClosed() {
        XCTAssertFalse(owns(procInfo(pgid: 500, fg: 500), canonical: true))
        XCTAssertFalse(owns(procInfo(pgid: 500, fg: 500), canonical: nil))
    }

    func testUnknownPanelTTYFailsClosed() {
        XCTAssertFalse(owns(procInfo(pgid: 500, fg: 500), panel: nil))
        let process = MailboxStdinBuffer.AgentProcess(pid: getpid(), startTime: 1)
        XCTAssertFalse(MailboxAgentForeground.agentOwnsTerminal(process: process, panelTTYName: nil))
        XCTAssertFalse(MailboxAgentForeground.agentOwnsTerminal(process: process, panelTTYName: "ttys-not-a-device"))
    }

    func testReusedPIDFailsClosed() {
        XCTAssertFalse(owns(procInfo(pgid: 500, fg: 500, start: 2_000_000)))
        XCTAssertFalse(owns(procInfo(pgid: 500, fg: 500), start: nil))
    }

    func testLiveProcessAndTerminalModeReads() throws {
        let info = try XCTUnwrap(MailboxAgentForeground.processTerminalInfo(pid: getpid()))
        XCTAssertEqual(info.processGroup, getpgrp())
        XCTAssertFalse(info.isZombie)
        XCTAssertGreaterThan(info.startTime, 0)
        XCTAssertEqual(MailboxAgentForeground.processTerminalInfo(pid: getpid())?.startTime, info.startTime)
        XCTAssertNil(MailboxAgentForeground.processTerminalInfo(pid: 0))

        var master: Int32 = -1
        var slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else { throw XCTSkip("openpty unavailable") }
        defer { close(master); close(slave) }
        let path = try XCTUnwrap(ttyname(slave).map { String(cString: $0) })
        var attrs = termios()
        XCTAssertEqual(tcgetattr(slave, &attrs), 0)
        attrs.c_lflag |= tcflag_t(ICANON)
        XCTAssertEqual(tcsetattr(slave, TCSANOW, &attrs), 0)
        XCTAssertEqual(MailboxAgentForeground.terminalIsCanonical(path: path), true)
        attrs.c_lflag &= ~tcflag_t(ICANON)
        XCTAssertEqual(tcsetattr(slave, TCSANOW, &attrs), 0)
        XCTAssertEqual(MailboxAgentForeground.terminalIsCanonical(path: path), false)
        XCTAssertNil(MailboxAgentForeground.terminalIsCanonical(path: "/dev/c11-no-such-tty"))
    }
}

/// C11-407. A socket Return on a composer with nothing to submit starts no
/// turn. The socket path reads the composer first and again after the
/// settle; when nothing changed, the submit it recorded is taken back.
final class MailboxNoOpReturnTests: XCTestCase {
    func testDelayedReturnRefusesAReplacedAttachmentEvenWithAnEmptyComposer() {
        XCTAssertFalse(MailboxNoOpReturn.shouldSubmitDelayedReturn(
            operatorInputAtDispatch: nil, operatorInputAtReturn: nil,
            dispatchState: .empty, freshState: .empty, generationIsCurrent: false))
    }
    private let panel = UUID()

    private func t(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: 1_000 + seconds)
    }

    private func region(_ text: String = "│ ❯ Reply with ALPHA", cursorX: Int = 4, complete: Bool = true) -> PromptRegionSnapshot {
        let bytes = Data(text.utf8)
        var cells: [PromptRegionCell] = []
        var offset = 0
        for scalar in text.unicodeScalars {
            let length = String(scalar).utf8.count
            cells.append(PromptRegionCell(textOffset: offset, textLength: length, faint: false, italic: true))
            offset += length
        }
        return PromptRegionSnapshot(
            cursorX: cursorX, cursorY: 0, cursorPendingWrap: false, complete: complete,
            rows: [PromptRegionRow(screenY: 0, cellRange: 0..<cells.count, softWrap: false, wrapContinuation: false)],
            cells: cells, text: bytes
        )
    }

    private func gate(_ buffer: MailboxStdinBuffer, journalTurnOpen: Bool = false, at now: Date) -> MailboxStdinBuffer.PromptGate {
        buffer.promptGate(surfaceId: panel, isAgentKind: true, agentOwnsTerminal: true,
                          journalTurnOpen: journalTurnOpen, now: now)
    }

    /// At its prompt, a Return on the suggestion closes the gate; taking it
    /// back reopens it as a new idle period, so mail that arrived after the
    /// Return is not skipped as already rung in the old one.
    func testReturnOnAPromptIsTakenBackAsANewIdlePeriod() {
        var buffer = MailboxStdinBuffer()
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: t(0))
        let oldEpoch = buffer.ringEpoch(surfaceId: panel)
        let mark = buffer.noOpReturnMark(surfaceId: panel, at: t(10))
        buffer.noteSubmit(surfaceId: panel, at: t(10.4))
        XCTAssertEqual(gate(buffer, at: t(11)), .closed)
        XCTAssertTrue(buffer.retractNoOpReturn(surfaceId: panel, mark: mark, now: t(11.5)))
        XCTAssertEqual(gate(buffer, at: t(11.5)), .open)
        XCTAssertNotEqual(buffer.ringEpoch(surfaceId: panel), oldEpoch)
        XCTAssertEqual(buffer.agentTurn(surfaceId: panel), .init(atPrompt: true, since: t(11.5)))
    }

    /// An agent whose turn was unknown goes back to unknown, not to a held
    /// gate: the 2 minute submit window is gone.
    func testUnknownTurnComesBackUnknown() {
        var buffer = MailboxStdinBuffer()
        buffer.noteAgentAttached(surfaceId: panel, at: t(0))
        let mark = buffer.noOpReturnMark(surfaceId: panel, at: t(10))
        buffer.noteSubmit(surfaceId: panel, at: t(10.4))
        XCTAssertEqual(gate(buffer, at: t(11)), .closed)
        XCTAssertTrue(buffer.retractNoOpReturn(surfaceId: panel, mark: mark, now: t(11.5)))
        XCTAssertEqual(gate(buffer, at: t(11.5)), .unknown)
    }

    /// Anything from the agent after the mark keeps the submit: a turn
    /// report, a duplicate working report, or a session attach.
    func testAnAgentReportAfterTheMarkKeepsTheSubmit() {
        for report in 0..<3 {
            var buffer = MailboxStdinBuffer()
            buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: t(0))
            let mark = buffer.noOpReturnMark(surfaceId: panel, at: t(10))
            buffer.noteSubmit(surfaceId: panel, at: t(10.4))
            switch report {
            case 0: buffer.noteAgentTurn(surfaceId: panel, atPrompt: false, at: t(10.6))
            case 1: buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: t(10.6))
            default: buffer.noteAgentAttached(surfaceId: panel, at: t(10.6))
            }
            let before = buffer.agentTurn(surfaceId: panel)
            XCTAssertFalse(buffer.retractNoOpReturn(surfaceId: panel, mark: mark, now: t(11.5)), "report \(report)")
            XCTAssertEqual(buffer.agentTurn(surfaceId: panel), before)
        }
    }

    /// The agent exited after the mark (its shell came back): the Return is
    /// not taken back, and no turn is made up for a panel with no agent.
    func testAnAgentThatExitedIsNotGivenATurnBack() {
        var buffer = MailboxStdinBuffer()
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: t(0))
        let mark = buffer.noOpReturnMark(surfaceId: panel, at: t(10))
        buffer.noteSubmit(surfaceId: panel, at: t(10.4))
        buffer.forgetAgent(surfaceId: panel)
        XCTAssertFalse(buffer.retractNoOpReturn(surfaceId: panel, mark: mark, now: t(11.5)))
        XCTAssertNil(buffer.agentTurn(surfaceId: panel))
    }

    /// No submit after the mark: nothing to take back.
    func testNothingToTakeBackWithoutASubmit() {
        var buffer = MailboxStdinBuffer()
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: t(0))
        buffer.noteSubmit(surfaceId: panel, at: t(5))
        let mark = buffer.noOpReturnMark(surfaceId: panel, at: t(10))
        XCTAssertFalse(buffer.retractNoOpReturn(surfaceId: panel, mark: mark, now: t(11)))
    }

    /// Only an empty or suggestion composer is probed. A draft, a dialog, an
    /// unreadable or unavailable prompt keeps today's submit edge.
    func testOnlyEmptyOrSuggestionIsProbed() {
        XCTAssertTrue(MailboxNoOpReturn.admits(.empty))
        XCTAssertTrue(MailboxNoOpReturn.admits(.suggestion))
        for state in [PromptInputState.draft, .dialog, .unknown, .unavailable] {
            XCTAssertFalse(MailboxNoOpReturn.admits(state), state.rawValue)
        }
    }

    /// A delayed bare Return is withheld only for a changed operator stamp or
    /// a positive draft classification. A failed or unknown read still sends.
    func testDelayedReturnSuppressesOnlyForOperatorInputOrPositiveDraftRead() {
        let dispatchedAt = t(10)
        XCTAssertFalse(MailboxNoOpReturn.shouldSubmitDelayedReturn(
            operatorInputAtDispatch: dispatchedAt,
            operatorInputAtReturn: t(11),
            dispatchState: .empty,
            freshState: .unknown
        ))
        XCTAssertFalse(MailboxNoOpReturn.shouldSubmitDelayedReturn(
            operatorInputAtDispatch: nil,
            operatorInputAtReturn: t(11),
            dispatchState: nil,
            freshState: nil
        ))
        XCTAssertFalse(MailboxNoOpReturn.shouldSubmitDelayedReturn(
            operatorInputAtDispatch: dispatchedAt,
            operatorInputAtReturn: dispatchedAt,
            dispatchState: .empty,
            freshState: .draft
        ))
        XCTAssertTrue(MailboxNoOpReturn.shouldSubmitDelayedReturn(
            operatorInputAtDispatch: dispatchedAt,
            operatorInputAtReturn: dispatchedAt,
            dispatchState: .draft,
            freshState: .draft
        ), "a Return already admitted on a known draft must still submit")
        for state in [PromptInputState.empty, .suggestion, .dialog, .unknown, .unavailable] {
            XCTAssertTrue(MailboxNoOpReturn.shouldSubmitDelayedReturn(
                operatorInputAtDispatch: dispatchedAt,
                operatorInputAtReturn: dispatchedAt,
                dispatchState: .empty,
                freshState: state
            ), "\(state.rawValue) must preserve the existing Return")
        }
        XCTAssertTrue(MailboxNoOpReturn.shouldSubmitDelayedReturn(
            operatorInputAtDispatch: dispatchedAt,
            operatorInputAtReturn: dispatchedAt,
            dispatchState: .empty,
            freshState: nil
        ), "a failed/busy read must preserve the existing Return")
    }

    /// The submit is taken back only when the composer still reads empty or
    /// a suggestion, every cell and the cursor are unchanged, both reads are
    /// complete, and the journal shows no turn.
    func testRetractNeedsAnUnchangedComposerAndNoJournalTurn() {
        let before = region()
        let probe = MailboxNoOpReturn.Probe(region: before, mark: .init(at: t(0), turn: nil, lastSubmit: nil))
        XCTAssertTrue(MailboxNoOpReturn.shouldRetract(probe: probe, after: before, afterState: .suggestion, journalTurnOpen: false))
        XCTAssertFalse(MailboxNoOpReturn.shouldRetract(probe: probe, after: before, afterState: .suggestion, journalTurnOpen: true))
        XCTAssertFalse(MailboxNoOpReturn.shouldRetract(probe: probe, after: before, afterState: .draft, journalTurnOpen: false))
        XCTAssertFalse(MailboxNoOpReturn.shouldRetract(probe: probe, after: nil, afterState: nil, journalTurnOpen: false))
        XCTAssertFalse(MailboxNoOpReturn.shouldRetract(probe: probe, after: region("│ ❯ "), afterState: .empty, journalTurnOpen: false),
                       "a suggestion that cleared means the Return took it")
        XCTAssertFalse(MailboxNoOpReturn.shouldRetract(probe: probe, after: region(cursorX: 5), afterState: .suggestion, journalTurnOpen: false))
        let clipped = MailboxNoOpReturn.Probe(region: region(complete: false), mark: probe.mark)
        XCTAssertFalse(MailboxNoOpReturn.shouldRetract(probe: clipped, after: region(complete: false), afterState: .suggestion, journalTurnOpen: false))
    }

    /// End to end on the queue: mail sent after a socket Return on the
    /// suggestion rings once the Return is taken back, even though the panel
    /// was rung earlier in the same idle period.
    func testMailAfterATakenBackReturnRings() {
        let store = MailboxStdinBufferStore()
        store.buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: t(0))
        store.doorbell.update(surfaceId: panel) { $0.beginAttempt(at: t(1), epoch: store.buffer.ringEpoch(surfaceId: panel)) }
        store.doorbell.update(surfaceId: panel) { $0.endAttempt() }
        let mark = store.buffer.noOpReturnMark(surfaceId: panel, at: t(10))
        store.buffer.noteSubmit(surfaceId: panel, at: t(10.4))
        XCTAssertTrue(store.buffer.retractNoOpReturn(surfaceId: panel, mark: mark, now: t(11.5)))
        let entry = MailboxStdinBuffer.Entry(id: "B", recipientName: "seat", block: "<c11-msg/>", bufferedAt: t(12))
        let admitted = MailboxStdinDelivery.deliver(
            state: store, surfaceId: panel, entry: entry,
            gate: MailboxStdinDelivery.Gate(isAgentKind: true, ownsTerminal: true, now: t(12)),
            logEvicted: { _ in },
            ringInput: { _ in
                var input = MailboxDoorbell.Input(prompt: .suggestion)
                input.epoch = store.buffer.ringEpoch(surfaceId: self.panel)
                input.rungThisEpoch = store.doorbell.ledger(for: self.panel).rung(in: input.epoch)
                input.unreadIds = ["B"]
                return input
            }
        )
        XCTAssertEqual(admitted, .doorbell(bytes: entry.block.utf8.count, effect: .ring))
    }
}

/// C11-522: exercise the production transfer, admission and off-main inbox lookup.
final class MailboxMoveStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 5_000)

    func testMoveRetainsWorkingClockPinnedProcessAndOriginalInbox() {
        let panel = UUID(), origin = UUID()
        var source = MailboxStdinBuffer(), destination = MailboxStdinBuffer()
        let process = MailboxStdinBuffer.AgentProcess(pid: 123, startTime: 456)
        source.noteAgentProcess(surfaceId: panel, process: process)
        source.noteAgentAttached(surfaceId: panel, at: now)
        source.noteAgentTurn(surfaceId: panel, atPrompt: true, at: now)
        source.noteSubmit(surfaceId: panel, at: now.addingTimeInterval(1))
        source.enqueue(surfaceId: panel, entry: .init(id: "held", recipientName: "agent",
            block: "held", bufferedAt: now, inboxWorkspaceId: origin))
        let epoch = source.ringEpoch(surfaceId: panel)
        let state = source.takePanel(panel)
        destination.restorePanel(panel, state: state)
        XCTAssertNil(source.agentProcess(surfaceId: panel))
        XCTAssertEqual(source.pendingCount(surfaceId: panel), 0)
        XCTAssertEqual(destination.agentProcess(surfaceId: panel), process)
        XCTAssertEqual(destination.ringEpoch(surfaceId: panel), epoch)
        XCTAssertEqual(destination.queuedEntries(surfaceId: panel).first?.inboxWorkspaceId, origin)
        // A delayed pre-submit idle report must not open the moved panel.
        destination.noteAgentTurn(surfaceId: panel, atPrompt: true, at: now)
        XCTAssertEqual(destination.promptGate(surfaceId: panel, isAgentKind: true,
            agentOwnsTerminal: true, journalTurnOpen: false, now: now.addingTimeInterval(2)), .closed)
        XCTAssertEqual(destination.workingDecayDeadline(surfaceId: panel), now.addingTimeInterval(121))
        destination.noteAgentTurn(surfaceId: panel, atPrompt: true, at: now.addingTimeInterval(3))
        XCTAssertEqual(destination.promptGate(surfaceId: panel, isAgentKind: true,
            agentOwnsTerminal: true, journalTurnOpen: false, now: now.addingTimeInterval(4)), .open)
    }

    func testPendingChecksRetainOriginAcrossMovesAndObserveDrain() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let panel = UUID(), origin = UUID(), destination = UUID()
        let inbox = MailboxLayout.inboxURL(state: root, workspaceId: origin, panelId: panel)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let entry = MailboxStdinBuffer.Entry(id: "held", recipientName: "agent", block: "held",
            bufferedAt: now, inboxWorkspaceId: origin)
        try Data("mail".utf8).write(to: inbox.appendingPathComponent("held.msg"))
        XCTAssertEqual(MailboxStdinDelivery.pendingIDs([entry], stateURL: root,
            workspaceId: destination, panelId: panel), ["held"])
        _ = try MailboxIO.claim(id: "held", inbox: inbox)
        XCTAssertEqual(MailboxStdinDelivery.pendingIDs([entry], stateURL: root,
            workspaceId: destination, panelId: panel), [])
    }

    func testArrivalLogsEveryEarlyHoldWithoutReadingOrTyping() {
        let cases: [(MailboxStdinDelivery.Gate, String)] = [
            (.init(isAgentKind: false), "not_agent"),
            (.init(isAgentKind: true, ownsTerminal: false), "agent_not_foreground"),
            (.init(ownsTerminal: true, journalTurnOpen: true), "gate_closed"),
            (.init(ownsTerminal: true, inputTransactionActive: true), "input_transaction"),
        ]
        for (gate, reason) in cases {
            let state = MailboxStdinBufferStore(), panel = UUID()
            var decisions: [MailboxDoorbell.Decision] = []
            var reads = 0
            let result = MailboxStdinDelivery.deliver(state: state, surfaceId: panel,
                entry: .init(id: "mail", recipientName: "agent", block: "mail", bufferedAt: now),
                gate: gate, logEvicted: { _ in XCTFail("unexpected eviction") },
                ringInput: { _ in reads += 1; return .init() },
                noteRing: { decision, _ in decisions.append(decision) })
            XCTAssertEqual(result, .buffered(bytes: 4), reason)
            XCTAssertEqual(decisions, [.skip(reason: reason)], reason)
            XCTAssertEqual(reads, 0, reason)
            XCTAssertEqual(state.buffer.pendingCount(surfaceId: panel), 1, reason)
        }
    }

    func testPostStatGateRefusesChangedDraftDialogShellAndTransaction() {
        let state = MailboxStdinBufferStore(), panel = UUID()
        let open = MailboxStdinDelivery.Gate(ownsTerminal: true, now: now)
        // The pending stat owns a reservation, not a right to paste over newer input.
        for (prompt, reason): (PromptInputState, String) in [(.draft, "draft"), (.dialog, "dialog")] {
            XCTAssertEqual(MailboxStdinDelivery.typedDecision(state: state, surfaceId: panel,
                gate: open, input: .init(inFlight: true, prompt: prompt)), .skip(reason: reason))
        }
        XCTAssertEqual(MailboxStdinDelivery.typedDecision(state: state, surfaceId: panel,
            gate: .init(isAgentKind: false, ownsTerminal: false), input: .init()), .skip(reason: "not_agent"))
        XCTAssertEqual(MailboxStdinDelivery.typedDecision(state: state, surfaceId: panel,
            gate: .init(ownsTerminal: true, inputTransactionActive: true), input: .init()), .skip(reason: "input_transaction"))
        XCTAssertEqual(MailboxStdinDelivery.typedDecision(state: state, surfaceId: panel,
            gate: .init(ownsTerminal: false), input: .init()), .skip(reason: "agent_not_foreground"))
        // C11-712: no report says where this agent's turn is, so an empty composer rings only when the same
        // read shows the agent idle.
        XCTAssertEqual(MailboxStdinDelivery.typedDecision(state: state, surfaceId: panel,
            gate: open, input: .init(inFlight: true, prompt: .empty, idleScreen: .idle)), .ring)
        XCTAssertEqual(MailboxStdinDelivery.typedDecision(state: state, surfaceId: panel,
            gate: open, input: .init(inFlight: true, prompt: .empty)), .skip(reason: MailboxIdleScreen.hold))
        state.buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: now.addingTimeInterval(-5))
        XCTAssertEqual(MailboxStdinDelivery.typedDecision(state: state, surfaceId: panel,
            gate: open, input: .init(inFlight: true, prompt: .empty)), .ring)
    }
}

/// C11H-238 (F3): local hc agent ownership is probed off main, only when what
/// the probe answers for changed, and only the newest answer is applied.
final class HCLocalOwnershipTrackerTests: XCTestCase {
    private let panel = UUID()
    private let born: UInt64 = 1_700_000_000_000_000
    private let device: dev_t = 0x1234

    private func record(foreground pid: Int32? = 4100, tty: String? = "/dev/ttys042") -> HCTerminalRecord {
        HCTerminalRecord(key: HCTerminalKey(owningCoreID: "core", localAddress: "t1"), state: .running, pid: 99,
                         foreground: HCForeground(pid: pid, name: "claude"), tty: tty)
    }

    private func key(_ record: HCTerminalRecord, known: String? = "/dev/ttys042",
                     process: MailboxStdinBuffer.AgentProcess? = nil) -> HCLocalOwnershipKey {
        HCLocalOwnershipKey(record: record, knownTTY: known, process: process)
    }

    func testAnOwnerIsNotProbedAgainWhileItsKeyHolds() {
        var tracker = HCLocalOwnershipTracker()
        let r = record(), k = key(r)
        let now = Date()
        let first = tracker.observe(panel: panel, key: k, record: r, now: now, force: false)
        XCTAssertNotNil(first)
        XCTAssertNil(tracker.observe(panel: panel, key: k, record: r, now: now, force: false), "in flight answers")
        guard case .current = tracker.accept(panel: panel, generation: first!, currentKey: { _ in k }) else { return XCTFail() }
        XCTAssertNil(tracker.settle(panel: panel, key: k, owned: true))
        for second in 1...50 {
            XCTAssertNil(tracker.observe(panel: panel, key: k, record: r, now: now.addingTimeInterval(Double(second)), force: false),
                         "a title or status change with the same key probes nothing")
        }
    }

    func testAChangedForegroundStartTimeOrTTYProbesAgain() {
        var tracker = HCLocalOwnershipTracker()
        let r = record()
        let held = MailboxStdinBuffer.AgentProcess(pid: 4100, startTime: born)
        let k = key(r, process: held)
        let now = Date()
        let g = tracker.observe(panel: panel, key: k, record: r, now: now, force: false)!
        _ = tracker.accept(panel: panel, generation: g, currentKey: { _ in k })
        _ = tracker.settle(panel: panel, key: k, owned: true)
        // The agent exits; a shell (another pid) takes the foreground.
        let shell = record(foreground: 4200)
        XCTAssertNotNil(tracker.observe(panel: panel, key: key(shell, process: held), record: shell, now: now, force: false),
                        "a cached owner never survives a new foreground")
        // The same pid reused by another process: a new start time.
        let reused = MailboxStdinBuffer.AgentProcess(pid: 4100, startTime: born + 5)
        XCTAssertNotNil(tracker.observe(panel: panel, key: key(r, process: reused), record: r, now: now, force: false))
        // Another tty.
        XCTAssertNotNil(tracker.observe(panel: panel, key: key(r, known: "/dev/ttys043", process: reused), record: r,
                                        now: now, force: false))
    }

    func testAnOlderProbesAnswerIsNeverAppliedAfterANewerObservation() {
        var tracker = HCLocalOwnershipTracker()
        let a = record(), b = record(foreground: 4300)
        let now = Date()
        let old = tracker.observe(panel: panel, key: key(a), record: a, now: now, force: false)!
        let new = tracker.observe(panel: panel, key: key(b), record: b, now: now, force: false)!
        XCTAssertEqual(tracker.accept(panel: panel, generation: old, currentKey: { self.key($0) }), .dropped)
        XCTAssertEqual(tracker.accept(panel: panel, generation: new, currentKey: { self.key($0) }), .current(key(b), b))
    }

    func testAnAnswerForAReplacedAgentProcessIsStale() {
        var tracker = HCLocalOwnershipTracker()
        let r = record()
        let g = tracker.observe(panel: panel, key: key(r), record: r, now: Date(), force: false)!
        // A hook registered the agent while the probe ran.
        let hooked = MailboxStdinBuffer.AgentProcess(pid: 4100, startTime: born)
        XCTAssertEqual(tracker.accept(panel: panel, generation: g, currentKey: { self.key($0, process: hooked) }), .stale(r))
    }

    func testNoOwnerIsProbedAgainOnABackoffAndOnAChangedRecordAtMostEveryTwoSeconds() {
        var tracker = HCLocalOwnershipTracker()
        let r = record(), k = key(r)
        let now = Date()
        let g = tracker.observe(panel: panel, key: k, record: r, now: now, force: false)!
        _ = tracker.accept(panel: panel, generation: g, currentKey: { _ in k })
        XCTAssertEqual(tracker.settle(panel: panel, key: k, owned: false), 1)
        XCTAssertNil(tracker.observe(panel: panel, key: k, record: r, now: now.addingTimeInterval(1), force: false))
        XCTAssertNotNil(tracker.retryRecord(panel: panel, key: k))
        let again = tracker.observe(panel: panel, key: k, record: r, now: now.addingTimeInterval(2.5), force: false)
        XCTAssertNotNil(again)
        XCTAssertNil(tracker.retryRecord(panel: panel, key: k), "in flight: the scheduled retry stands down")
        _ = tracker.accept(panel: panel, generation: again!, currentKey: { _ in k })
        XCTAssertEqual(tracker.settle(panel: panel, key: k, owned: false), 2)
        var delays: [TimeInterval] = []
        for _ in 0..<10 {
            let next = tracker.observe(panel: panel, key: k, record: r, now: now, force: true)!
            _ = tracker.accept(panel: panel, generation: next, currentKey: { _ in k })
            if let delay = tracker.settle(panel: panel, key: k, owned: false) { delays.append(delay) }
        }
        XCTAssertEqual(delays, [4, 8, 16, 32], "the backoff is bounded")
    }

    /// The probe itself, against fixed kernel facts: a foreground agent in raw
    /// mode owns; one in canonical mode (a print run) is a candidate that does
    /// not own; a non-foreground process is no candidate.
    func testTheProbeFailsClosed() {
        let pid: pid_t = 4100, born = self.born, device = self.device
        func kernel(foreground: Bool, canonical: Bool) -> MailboxAgentForeground.Kernel {
            MailboxAgentForeground.Kernel(
                processInfo: { $0 == pid ? .init(processGroup: pid, terminalForegroundGroup: foreground ? pid : pid + 1,
                                                 terminalDevice: device, isZombie: false, startTime: born) : nil },
                ttyDevice: { $0.hasSuffix("ttys042") ? device : nil },
                isCanonical: { _ in canonical })
        }
        let r = record()
        let raw = HCLocalOwnershipVerdict.probe(key(r), kernel: kernel(foreground: true, canonical: false))
        XCTAssertFalse(raw.ownsCurrent)
        XCTAssertEqual(raw.candidate, .init(pid: pid, startTime: born))
        XCTAssertTrue(raw.candidateOwns)
        let held = HCLocalOwnershipVerdict.probe(key(r, process: .init(pid: pid, startTime: born)),
                                                 kernel: kernel(foreground: true, canonical: false))
        XCTAssertTrue(held.ownsCurrent)
        let printRun = HCLocalOwnershipVerdict.probe(key(r), kernel: kernel(foreground: true, canonical: true))
        XCTAssertFalse(printRun.candidateOwns)
        let background = HCLocalOwnershipVerdict.probe(key(r), kernel: kernel(foreground: false, canonical: false))
        XCTAssertNil(background.candidate)
        let otherTTY = HCLocalOwnershipVerdict.probe(key(r, known: "/dev/ttys099"), kernel: kernel(foreground: true, canonical: false))
        XCTAssertNil(otherTTY.candidate, "a tty the agent is not on is never relearned")
    }
}
