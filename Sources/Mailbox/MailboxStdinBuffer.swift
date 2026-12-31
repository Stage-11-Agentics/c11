import Foundation

/// Per-panel queue of mailbox envelopes waiting for a doorbell ring.
///
/// The dispatcher copies each envelope into the recipient's inbox before this
/// queue sees it. The ring types one invitation line. It does not paste a
/// `<c11-msg>` block and it does not claim the file. `c11 mailbox recv --ack`,
/// Claude's Stop hook and a harness-confirmed inline delivery are what move the
/// file to `_read/`.
///
/// **Agent panels.** The shell stays `.commandRunning` for the life of the
/// TUI, so the gate is the agent's own turn edge (`report_agent_activity`,
/// hooks, the Codex turn-complete notify, transcript turn ends, and every
/// submit Return):
///
///   - at its prompt, and the prompt edge is newer than the last submit →
///     the prompt is open and the doorbell may ring;
///   - mid-turn → the envelope stays queued until the next prompt edge. A
///     turn holds while the journal says it is in progress (a long tool call
///     with no output included), or while its working edge or submit is
///     younger than `unsupportedWorkingDecay`;
///   - no turn edge since the agent attached, or a working state nothing
///     supports any more → unknown. Unknown may ring, and the ring still
///     needs the screen to show an empty composer (C11-398);
///   - an operator key does not close the prompt. The doorbell waits out a
///     short quiet window, then rings if the composer is still empty.
///
/// **Nothing else is typed into.** A line plus Return into a shell, `vim`,
/// a pipeline, or an agent that is not reading its terminal would run or
/// corrupt whatever is there. The ring types only into an interactive agent
/// (its wrapper's `C11_AGENT_INTERACTIVE_PID`) whose process group the kernel
/// reports as the terminal's foreground (`MailboxAgentForeground`). Mail for
/// any other panel stays in the inbox. A shell prompt edge drops this queue
/// and types nothing. The inbox keeps the envelopes.
///
/// **Pure and clock-injected.** No PTY and no `Workspace` instance. Production
/// mutates this on the main actor.
struct MailboxStdinBuffer {

    /// One queued envelope. `block` is the framed text kept for the dispatch
    /// log. The ring does not type it.
    struct Entry: Equatable {
        let id: String
        let recipientName: String
        let block: String
        let bufferedAt: Date
        /// Mail stays in the inbox where it arrived when its panel moves.
        var inboxWorkspaceId: UUID? = nil
        /// The recipient panel, so its dispatch rows name it exactly (C11-550).
        var recipientPanelId: UUID? = nil
    }

    /// The last agent turn edge c11 saw for a panel.
    struct AgentTurn: Equatable {
        var atPrompt: Bool
        var since: Date
    }

    /// What a queue drop is reacting to. An agent prompt rings. A shell
    /// prompt drops the queue and types nothing.
    enum FlushTrigger: Equatable {
        case agentPrompt
        case shellPrompt
    }

    /// What the turn clock allows. `unknown` may ring only when the screen
    /// read shows the agent idle at its prompt with an empty composer
    /// (`MailboxIdleScreen`); `open` needs only the empty composer.
    enum PromptGate: Equatable {
        case open
        case unknown
        case closed
    }

    /// Max queued entries per panel. A broadcast storm into a busy panel
    /// can't grow the queue without bound; the oldest is evicted and the
    /// inbox still holds it.
    static let perSurfaceCap = 64

    /// A working edge or submit with no journal turn behind it holds the gate
    /// this long, then reads as unknown. A real turn start reaches the journal
    /// within seconds (a hook at once, a transcript poll within 10 s).
    static let unsupportedWorkingDecay: TimeInterval = 120

    private var queues: [UUID: [Entry]] = [:]
    private var turns: [UUID: AgentTurn] = [:]
    private var lastSubmitAt: [UUID: Date] = [:]
    /// The newest agent report or attach, deduplicated or not. A Return is
    /// only taken back while nothing from the agent has arrived since.
    private var lastReportedAt: [UUID: Date] = [:]
    /// When the agent's session last started or re-attached.
    private var attachedAt: [UUID: Date] = [:]
    /// The interactive agent process each panel's turn edges came from
    /// (`C11_AGENT_INTERACTIVE_PID`). A ring types only while this process's
    /// group owns the panel's terminal.
    private var agentPids: [UUID: AgentProcess] = [:]
    /// C11-751: panels whose last turn ended with a prompt queued in it (`noteTurnEndedWithQueuedPrompt`).
    private var queuedTurnEnds: [UUID: QueuedTurnEnd] = [:]

    /// C11-751: the end of a turn that had a prompt queued in it. Claude Code either handed that prompt to
    /// the turn (the agent is now idle) or starts a turn for it now, with no report until that turn's first
    /// tool call. Nothing tells the two apart at the turn's end, so the agent is not at its prompt on that
    /// end's word: the gate is closed until `until`, and after it the turn is unknown, so a ring needs a
    /// screen that shows the agent idle. The agent's next reported turn edge ends this.
    struct QueuedTurnEnd: Equatable {
        var endedAt: Date
        var until: Date
    }

    /// How long after such a turn's end the gate stays closed whatever the screen shows.
    static let queuedTurnSettle: TimeInterval = 10

    /// Runtime state follows the same terminal through a workspace move.
    /// Keeping the submit and report clocks prevents a move from opening a
    /// working turn or reviving a stale idle report.
    struct PanelState: Equatable {
        var queue: [Entry]
        var turn: AgentTurn?
        var lastSubmit: Date?
        var lastReported: Date?
        var attached: Date?
        var process: AgentProcess?
        var queuedTurnEnd: QueuedTurnEnd? = nil
    }

    mutating func takePanel(_ surfaceId: UUID) -> PanelState {
        let state = PanelState(
            queue: queuedEntries(surfaceId: surfaceId), turn: turns[surfaceId],
            lastSubmit: lastSubmitAt[surfaceId], lastReported: lastReportedAt[surfaceId],
            attached: attachedAt[surfaceId], process: agentPids[surfaceId],
            queuedTurnEnd: queuedTurnEnds[surfaceId]
        )
        removeSurface(surfaceId)
        return state
    }

    mutating func restorePanel(_ surfaceId: UUID, state: PanelState) {
        queues[surfaceId] = state.queue.isEmpty ? nil : state.queue
        turns[surfaceId] = state.turn
        lastSubmitAt[surfaceId] = state.lastSubmit
        lastReportedAt[surfaceId] = state.lastReported
        attachedAt[surfaceId] = state.attached
        agentPids[surfaceId] = state.process
        queuedTurnEnds[surfaceId] = state.queuedTurnEnd
    }

    /// An interactive agent process, pinned by its start time so a later
    /// process that reuses the PID (an editor, a shell) is never mistaken
    /// for it.
    struct AgentProcess: Equatable {
        let pid: pid_t
        let startTime: UInt64?
    }

    /// Whether the doorbell may look at the screen. `open`: the agent
    /// reported its prompt. `closed`: not an agent that owns its terminal, or
    /// a turn some signal still supports. `unknown`: nothing says the agent is
    /// mid-turn. An operator key newer than the last submit does not close
    /// the prompt: the doorbell waits out that key, then rings.
    ///
    /// `journalTurnOpen` is the journal's live working or blocked phase. It
    /// is what holds a long tool call that prints nothing.
    ///
    /// C11H-237: `remoteCoreWorking` is a terminal on another machine whose
    /// core says its agent is working or blocked. There the doorbell rings
    /// only on a recorded at-prompt edge, never on an unknown turn: a relayed
    /// hook carries no PID, so a headless run nested in a running turn can
    /// send it, and the core's word is the second witness. The at-prompt
    /// check stays first, so a remote Codex's own turn end still opens the
    /// gate over a stale `working` (C11H-123).
    func promptGate(
        surfaceId: UUID,
        isAgentKind: Bool,
        agentOwnsTerminal: Bool,
        journalTurnOpen: Bool,
        remoteCoreWorking: Bool = false,
        now: Date
    ) -> PromptGate {
        guard agentOwnsTerminal, isAgent(surfaceId: surfaceId, isAgentKind: isAgentKind) else {
            return .closed
        }
        if let turn = turns[surfaceId], turn.atPrompt { return .open }
        if journalTurnOpen { return .closed }
        if let deadline = workingDecayDeadline(surfaceId: surfaceId), now < deadline { return .closed }
        if remoteCoreWorking { return .closed }
        return .unknown
    }

    /// When an unsupported working edge or submit stops holding the gate.
    /// Nil when there is none. The caller looks again at this time.
    func workingDecayDeadline(surfaceId: UUID) -> Date? {
        // C11-751: after a turn that ended with a prompt queued in it, that end's own window decides, and a
        // submit since the end holds as any submit does. The end itself is not a working edge to decay.
        if let ended = queuedTurnEnds[surfaceId] {
            guard let submit = lastSubmitAt[surfaceId], submit > ended.endedAt else { return ended.until }
            return max(ended.until, submit.addingTimeInterval(Self.unsupportedWorkingDecay))
        }
        var newest = lastSubmitAt[surfaceId]
        if let turn = turns[surfaceId], !turn.atPrompt {
            newest = max(newest ?? turn.since, turn.since)
        }
        return newest?.addingTimeInterval(Self.unsupportedWorkingDecay)
    }

    func isAgent(surfaceId: UUID, isAgentKind: Bool) -> Bool {
        isAgentKind || turns[surfaceId] != nil
    }

    // MARK: - Agent turn edges

    /// An explicit lifecycle report: the agent reached its prompt
    /// (`atPrompt: true`) or started working. A prompt edge stamped before the
    /// newest submit is stale: the agent has had input since. A transcript
    /// turn end carries the agent's own clock, so one polled late is caught
    /// here; hook and wrapper edges are stamped when c11 receives them.
    mutating func noteAgentTurn(surfaceId: UUID, atPrompt: Bool, at now: Date) {
        lastReportedAt[surfaceId] = max(lastReportedAt[surfaceId] ?? now, now)
        // C11-751: the agent's own next turn edge says where it is again.
        queuedTurnEnds.removeValue(forKey: surfaceId)
        setTurn(surfaceId: surfaceId, atPrompt: atPrompt, at: now)
    }

    /// C11-751: a turn that had a prompt queued in it at `queuedAt` ended at `endedAt` (`QueuedTurnEnd`).
    /// The end opens a new working period, so mail that waits through it is a new ring period. The gate is
    /// closed for the decay window from when the prompt was queued, and for at least `queuedTurnSettle`
    /// from the end; after that the turn is unknown and never reads as at its prompt, whatever hc reports,
    /// until the agent's next turn edge.
    mutating func noteTurnEndedWithQueuedPrompt(surfaceId: UUID, queuedAt: Date, endedAt: Date) {
        lastReportedAt[surfaceId] = max(lastReportedAt[surfaceId] ?? endedAt, endedAt)
        turns[surfaceId] = AgentTurn(atPrompt: false, since: endedAt)
        queuedTurnEnds[surfaceId] = QueuedTurnEnd(endedAt: endedAt, until: max(
            queuedAt.addingTimeInterval(Self.unsupportedWorkingDecay), endedAt.addingTimeInterval(Self.queuedTurnSettle)))
    }

    func queuedTurnEnd(surfaceId: UUID) -> QueuedTurnEnd? { queuedTurnEnds[surfaceId] }

    private mutating func setTurn(surfaceId: UUID, atPrompt: Bool, at now: Date) {
        if atPrompt, let lastSubmit = lastSubmitAt[surfaceId], now < lastSubmit { return }
        if let current = turns[surfaceId], current.atPrompt == atPrompt { return }
        turns[surfaceId] = AgentTurn(atPrompt: atPrompt, since: now)
    }

    /// C11H-117: hc's status for a local terminal as a turn edge. A relaunch
    /// restores the panel with no turn state, and an agent idle through it
    /// reports nothing new, so hc's current status seeds the clock. hc's
    /// status can trail the agent's hooks, so it never overrides a newer edge:
    /// one stamped before the current turn edge, the latest submit, or the
    /// agent's attach is stale and ignored. True when the turn changed.
    @discardableResult
    mutating func noteHCStatusEdge(surfaceId: UUID, atPrompt: Bool, at stamp: Date) -> Bool {
        // C11-751: hc reports idle at the end of every turn, including one whose queued prompt Claude is
        // about to start. After such an end its idle is no evidence of where the agent is.
        if atPrompt, queuedTurnEnds[surfaceId] != nil { return false }
        if let turn = turns[surfaceId], turn.atPrompt == atPrompt || stamp < turn.since { return false }
        if let attached = attachedAt[surfaceId], stamp < attached { return false }
        if let submit = lastSubmitAt[surfaceId], stamp < submit { return false }
        noteAgentTurn(surfaceId: surfaceId, atPrompt: atPrompt, at: stamp)
        return turns[surfaceId]?.atPrompt == atPrompt
    }

    /// A submit Return reached the panel (operator, text box, `c11 send`, or
    /// a ring). `at` is the Return's own event time, captured where the key
    /// was handled: the edge reaches this buffer after an off-main hop, and a
    /// keystroke typed in between must still read as a draft. For a known
    /// agent, starts a turn.
    mutating func noteSubmit(surfaceId: UUID, at eventAt: Date) {
        lastSubmitAt[surfaceId] = max(lastSubmitAt[surfaceId] ?? .distantPast, eventAt)
        if let turn = turns[surfaceId], eventAt >= turn.since {
            setTurn(surfaceId: surfaceId, atPrompt: false, at: eventAt)
        }
    }

    /// A native route's invitation was accepted: it started a turn at
    /// `startedAt`, as a ring's Return does. A harness whose edges arrive
    /// through the journal (OpenCode's plugin) can lose a short turn's
    /// working edge to the newer idle snapshot, leaving the turn at the
    /// prompt it was rung in, so later mail reads as the same idle period.
    /// An idle report since `startedAt` ended that turn and opens the next
    /// idle period; otherwise the turn is working until one does. A working
    /// edge or prompt already seen after `startedAt` is kept.
    mutating func noteNativeTurnStarted(surfaceId: UUID, at startedAt: Date) {
        guard let turn = turns[surfaceId], turn.atPrompt, turn.since < startedAt else { return }
        lastSubmitAt[surfaceId] = max(lastSubmitAt[surfaceId] ?? .distantPast, startedAt)
        if let reported = lastReportedAt[surfaceId], reported > startedAt {
            turns[surfaceId] = AgentTurn(atPrompt: true, since: reported)
        } else {
            turns[surfaceId] = AgentTurn(atPrompt: false, since: startedAt)
        }
    }

    /// The turn state just before a socket Return lands on a composer that
    /// reads empty or a suggestion (C11-407).
    struct NoOpReturnMark: Equatable {
        let at: Date
        let turn: AgentTurn?
        let lastSubmit: Date?
    }

    func noOpReturnMark(surfaceId: UUID, at: Date) -> NoOpReturnMark {
        NoOpReturnMark(at: at, turn: turns[surfaceId], lastSubmit: lastSubmitAt[surfaceId])
    }

    /// Take back the submit edges a socket Return recorded when the composer
    /// showed it started no turn. Only while nothing else moved the turn: no
    /// agent report or attach since the mark, and the turn is the one the
    /// mark saw or the working state those submits made. A prompt the mark
    /// saw comes back as a new idle period, so mail that arrived after the
    /// Return is not skipped as already rung. True when it took them back.
    mutating func retractNoOpReturn(surfaceId: UUID, mark: NoOpReturnMark, now: Date) -> Bool {
        guard let submitted = lastSubmitAt[surfaceId], submitted >= mark.at,
              (lastReportedAt[surfaceId] ?? .distantPast) < mark.at else { return false }
        let current = turns[surfaceId]
        let movedBySubmit = current.map { !$0.atPrompt && $0.since >= mark.at } ?? false
        guard current == mark.turn || movedBySubmit else { return false }
        lastSubmitAt[surfaceId] = mark.lastSubmit
        if let turn = mark.turn, turn.atPrompt {
            turns[surfaceId] = AgentTurn(atPrompt: true, since: max(now, submitted))
        } else {
            turns[surfaceId] = mark.turn
        }
        return true
    }

    /// A session started or re-attached at `at` (`JournalMailboxBoundary`
    /// `attached`). Turn edges and submits from before it describe an earlier
    /// process, or the Return that launched this one, so the turn is unknown
    /// again. A newer edge stays.
    mutating func noteAgentAttached(surfaceId: UUID, at: Date) {
        lastReportedAt[surfaceId] = max(lastReportedAt[surfaceId] ?? at, at)
        attachedAt[surfaceId] = max(attachedAt[surfaceId] ?? at, at)
        if let turn = turns[surfaceId], turn.since <= at {
            turns.removeValue(forKey: surfaceId)
        }
        if let submit = lastSubmitAt[surfaceId], submit <= at {
            lastSubmitAt.removeValue(forKey: surfaceId)
        }
        queuedTurnEnds.removeValue(forKey: surfaceId)
    }

    /// The panel's shell is back at its prompt: whatever agent ran there has
    /// exited, so its turn edges no longer describe the panel.
    mutating func forgetAgent(surfaceId: UUID) {
        turns.removeValue(forKey: surfaceId)
        lastReportedAt.removeValue(forKey: surfaceId)
        attachedAt.removeValue(forKey: surfaceId)
        agentPids.removeValue(forKey: surfaceId)
        queuedTurnEnds.removeValue(forKey: surfaceId)
    }

    /// Record (or clear, with `nil`) the interactive agent process behind
    /// the panel's turn edges. A report for the PID already recorded keeps its
    /// pinned start time.
    mutating func noteAgentProcess(surfaceId: UUID, process: AgentProcess?) {
        guard let process else {
            agentPids.removeValue(forKey: surfaceId)
            return
        }
        if agentPids[surfaceId]?.pid == process.pid, agentPids[surfaceId]?.startTime != nil { return }
        agentPids[surfaceId] = process
    }

    func agentProcess(surfaceId: UUID) -> AgentProcess? {
        agentPids[surfaceId]
    }

    /// Inventory recovery discovers the already-running process, not a new
    /// SessionStart. Keep that process's newer turn edges; a repeated scan
    /// must never make a working agent appear idle. Birth also distinguishes
    /// a new process which happens to reuse the old numeric PID.
    @discardableResult
    mutating func relearnAgentProcess(surfaceId: UUID, process: AgentProcess) -> Bool {
        guard let startTime = process.startTime, startTime > 0,
              agentPids[surfaceId] != process else { return false }
        agentPids[surfaceId] = process
        noteAgentAttached(surfaceId: surfaceId,
            at: Date(timeIntervalSince1970: Double(startTime) / 1_000_000))
        return true
    }

    func agentPid(surfaceId: UUID) -> pid_t? {
        agentPids[surfaceId]?.pid
    }

    func agentTurn(surfaceId: UUID) -> AgentTurn? {
        turns[surfaceId]
    }

    /// The ring's idle period. A turn edge names it. With none, each attach
    /// is its own period, so a ring before a `/clear` or a second resume does
    /// not hold the mail that follows it.
    func ringEpoch(surfaceId: UUID) -> String {
        if let turn = turns[surfaceId] {
            return MailboxDoorbell.promptEpoch(since: turn.since, atPrompt: turn.atPrompt)
        }
        guard let attached = attachedAt[surfaceId] else { return "none" }
        return "\(Int64((attached.timeIntervalSince1970 * 1000).rounded()))|attach"
    }

    // MARK: - Queue

    /// Append an entry. Returns the evicted entry when the cap was exceeded
    /// (oldest dropped), else `nil`.
    @discardableResult
    mutating func enqueue(surfaceId: UUID, entry: Entry) -> Entry? {
        var queue = queues[surfaceId] ?? []
        queue.append(entry)
        var evicted: Entry?
        if queue.count > Self.perSurfaceCap {
            evicted = queue.removeFirst()
        }
        queues[surfaceId] = queue
        return evicted
    }

    func queuedEntries(surfaceId: UUID) -> [Entry] {
        queues[surfaceId] ?? []
    }

    /// Drop the queue only. Turn edges stay. A shell prompt uses this so a
    /// later ring cannot type into the shell. The inbox still holds the mail.
    mutating func takeQueue(surfaceId: UUID) -> [Entry] {
        queues.removeValue(forKey: surfaceId) ?? []
    }

    /// Remove one queued envelope. The inbox copy is untouched.
    mutating func removeQueued(surfaceId: UUID, id: String) -> Entry? {
        guard var queue = queues[surfaceId],
              let index = queue.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = queue.remove(at: index)
        if queue.isEmpty {
            queues.removeValue(forKey: surfaceId)
        } else {
            queues[surfaceId] = queue
        }
        return removed
    }

    /// Drop a panel's queue outright (panel closed). Returns any entries
    /// that were pending so the caller can log the drop; the inbox still
    /// holds them.
    @discardableResult
    mutating func removeSurface(_ surfaceId: UUID) -> [Entry] {
        turns.removeValue(forKey: surfaceId)
        lastSubmitAt.removeValue(forKey: surfaceId)
        lastReportedAt.removeValue(forKey: surfaceId)
        attachedAt.removeValue(forKey: surfaceId)
        agentPids.removeValue(forKey: surfaceId)
        queuedTurnEnds.removeValue(forKey: surfaceId)
        return queues.removeValue(forKey: surfaceId) ?? []
    }

    /// Prune queues for panels no longer present.
    mutating func retainOnly(surfaceIds: Set<UUID>) {
        queues = queues.filter { surfaceIds.contains($0.key) }
        turns = turns.filter { surfaceIds.contains($0.key) }
        lastSubmitAt = lastSubmitAt.filter { surfaceIds.contains($0.key) }
        lastReportedAt = lastReportedAt.filter { surfaceIds.contains($0.key) }
        queuedTurnEnds = queuedTurnEnds.filter { surfaceIds.contains($0.key) }
        attachedAt = attachedAt.filter { surfaceIds.contains($0.key) }
        agentPids = agentPids.filter { surfaceIds.contains($0.key) }
    }

    func pendingCount(surfaceId: UUID) -> Int {
        queues[surfaceId]?.count ?? 0
    }

    var isEmpty: Bool {
        queues.values.allSatisfy { $0.isEmpty }
    }
}

/// Class box so the delivery sequence can mutate the buffer and then ring
/// without an `inout` that overlaps the ring. Workspace holds one of these.
final class MailboxStdinBufferStore {
    var buffer = MailboxStdinBuffer()
    var doorbell = MailboxDoorbell.Ledgers()
}

/// Admit one envelope onto the doorbell queue. Tests call `deliver`; they
/// do not restage it. Nothing here pastes a block or claims the inbox file.
enum MailboxStdinDelivery {
    /// Off-main only. A moved panel can have unread mail in several retained
    /// inboxes. The entry remembers the arrival workspace; no file is moved.
    /// C11H-445: when this app process started. Mail accepted before it was
    /// the previous process's to ring, so an inbox rescan leaves it alone.
    static let processStartedAt: Date = {
        if let start = MailboxAgentForeground.processTerminalInfo(pid: getpid())?.startTime, start > 0 {
            return Date(timeIntervalSince1970: Double(start) / 1_000_000)
        }
        return Date()
    }()

    /// C11H-445: unread mail in a panel's inbox that its queue does not hold
    /// (`skipping`: queued or already rung), accepted at or after `since`,
    /// oldest first, at most the queue's cap. Push came on for the panel after
    /// this mail arrived: a launch still at its startup shell, or an agent
    /// started in a shell that had mail. Queued, it rings at the first idle
    /// like any other mail, with every ring check. File I/O: call off main.
    static func inboxEntriesToQueue(inbox: URL, inboxWorkspaceId: UUID, panelId: UUID, recipientName: String,
                                    skipping: Set<String>, since: Date) -> [MailboxStdinBuffer.Entry] {
        let found: [MailboxStdinBuffer.Entry] = MailboxDrain.pendingEntries(inbox: inbox).compactMap { url in
            let id = url.deletingPathExtension().lastPathComponent
            guard !skipping.contains(id), let at = MailboxReceiptStatus.ulidTime(id), at >= since,
                  let data = try? Data(contentsOf: url),
                  let envelope = try? MailboxEnvelope.validate(data: data) else { return nil }
            return MailboxStdinBuffer.Entry(
                id: id,
                recipientName: recipientName,
                block: StdinMailboxHandler.formatFramedBlock(envelope: envelope),
                bufferedAt: Date(),
                inboxWorkspaceId: inboxWorkspaceId,
                recipientPanelId: panelId
            )
        }
        return Array(found.suffix(MailboxStdinBuffer.perSurfaceCap))
    }

    static func pendingIDs(_ entries: [MailboxStdinBuffer.Entry], stateURL: URL,
                           workspaceId: UUID, panelId: UUID) -> Set<String> {
        Set(entries.compactMap { entry in
            let inbox = MailboxLayout.inboxURL(state: stateURL,
                workspaceId: entry.inboxWorkspaceId ?? workspaceId, panelId: panelId)
            return MailboxIO.isPending(id: entry.id, inbox: inbox) ? entry.id : nil
        })
    }

    /// How a submitted ring's Return reached the terminal.
    enum RingReturn: Equatable {
        /// A key event (`sendKeyNow`). It reports its own submit edge.
        case keyEvent
        /// Written through hc's input path. No key event reports it.
        case hcInput
    }

    /// A ring was submitted: it covers every envelope unread now, and its
    /// Return starts the agent's turn. A Return hc wrote is no key event, so
    /// it is recorded here as the submit. Without it a harness that reports
    /// only turn ends (Codex) stays in the idle period it was rung in, and
    /// its next turn end opens no new one (C11H-163).
    static func recordRingSubmitted(state: MailboxStdinBufferStore, surfaceId: UUID, unread: Set<String>,
                                    via route: RingReturn, at now: Date) {
        state.doorbell.update(surfaceId: surfaceId) { ledger in
            MailboxDoorbellSequence.coverAfterSubmit(ledger: &ledger, unread: unread)
        }
        if route == .hcInput {
            state.buffer.noteSubmit(surfaceId: surfaceId, at: now)
        }
    }

    /// Where each entry's envelope sits, for a native route that carries text.
    static func inlineSources(_ entries: [MailboxStdinBuffer.Entry], stateURL: URL,
                              workspaceId: UUID, panelId: UUID) -> [MailboxInlineBatch.Source] {
        entries.map { entry in
            MailboxInlineBatch.Source(id: entry.id, inbox: MailboxLayout.inboxURL(
                state: stateURL, workspaceId: entry.inboxWorkspaceId ?? workspaceId, panelId: panelId))
        }
    }

    struct Gate: Equatable {
        var panelPresent: Bool = true
        var nativeRoute: Bool = false
        var nativeCanQueue: Bool = false
        var isAgentKind: Bool = true
        var ownsTerminal: Bool = false
        /// C11H-184: hc reports an agent in front of this terminal that c11
        /// has not confirmed yet (after a relaunch until recovery relearns it,
        /// or a remote terminal while its link reconnects). Mail waits; it is
        /// not a panel c11 cannot ring.
        var ownershipPending: Bool = false
        var lastOperatorKeyAt: Date? = nil
        var inputTransactionActive: Bool = false
        var inputTransactionEpoch: UInt64 = 0
        var surfaceAttached: Bool = true
        /// The journal is live and its phase is working or blocked.
        var journalTurnOpen: Bool = false
        /// C11-751: the journal is live and blocked on a question or a plan review (`journalAskOpen`).
        var journalAskOpen: Bool = false
        /// C11H-237: a terminal on another machine whose core says its agent
        /// is working or blocked, and since when it has said so.
        var remoteCoreWorking: Bool = false
        var remoteCoreWorkingSince: Date? = nil
        var now: Date = Date()
    }

    struct LogLine {
        var entry: MailboxStdinBuffer.Entry
        var outcome: MailboxDispatchLog.HandlerOutcome
        var bytes: Int?
    }

    enum AdmitResult: Equatable {
        case ok(bytes: Int)
        case buffered(bytes: Int)
        /// The doorbell line, or a wait. A `.keep` stays `.buffered`.
        /// The block is never pasted.
        case doorbell(bytes: Int, effect: MailboxDoorbell.Arrival)
    }

    /// A reported lifecycle edge. An idle edge is the only one that flushes.
    static func noteReported(
        state: MailboxStdinBufferStore,
        surfaceId: UUID,
        activity: SidebarActivityState,
        at eventAt: Date,
        agentPid: pid_t?,
        processStartTime: UInt64?,
        flush: () -> Void
    ) {
        if let agentPid {
            state.buffer.noteAgentProcess(
                surfaceId: surfaceId,
                process: .init(pid: agentPid, startTime: processStartTime)
            )
        }
        state.buffer.noteAgentTurn(surfaceId: surfaceId, atPrompt: activity == .idle, at: eventAt)
        if activity == .idle {
            flush()
        }
    }

    /// Admit one envelope: enqueue it, and ring when the agent is at its
    /// prompt or its turn is unknown. Nothing is pasted. The inbox copy is not
    /// claimed here.
    ///
    /// A live agent TUI keeps the shell `.commandRunning` for life, so that is
    /// never turn evidence. Mid-turn this gate only enqueues; a turn held only
    /// by its decay window reports the deadline through `noteHeldUntil`. The
    /// Bool asks for a prompt-screen read; callers pass false first.
    static func deliver(
        state: MailboxStdinBufferStore,
        surfaceId: UUID,
        entry: MailboxStdinBuffer.Entry,
        gate: Gate,
        logEvicted: (MailboxStdinBuffer.Entry) -> Void,
        ringInput: ((Bool) -> MailboxDoorbell.Input)? = nil,
        noteRing: ((MailboxDoorbell.Decision, MailboxDoorbell.Arrival) -> Void)? = nil,
        noteHeldUntil: ((Date) -> Void)? = nil,
        noteInputTransactionHeld: (() -> Void)? = nil
    ) -> AdmitResult {
        if let evicted = state.buffer.enqueue(surfaceId: surfaceId, entry: entry) {
            logEvicted(evicted)
        }
        let bytes = entry.block.utf8.count
        let promptGate = state.buffer.promptGate(
            surfaceId: surfaceId,
            isAgentKind: gate.isAgentKind,
            agentOwnsTerminal: gate.ownsTerminal,
            journalTurnOpen: gate.journalTurnOpen,
            remoteCoreWorking: gate.remoteCoreWorking,
            now: gate.now
        )
        if promptGate == .closed, let deadline = heldUntil(state: state, surfaceId: surfaceId, gate: gate) {
            noteHeldUntil?(deadline)
        }
        if gate.inputTransactionActive && !gate.nativeRoute {
            noteRing?(.skip(reason: "input_transaction"), .keep(reason: "input_transaction"))
            noteInputTransactionHeld?()
            return .buffered(bytes: bytes)
        }
        guard promptGate != .closed || (gate.nativeRoute && gate.nativeCanQueue && gate.ownsTerminal) else {
            let reason = closedGateReason(state: state, surfaceId: surfaceId, gate: gate)
            noteRing?(.skip(reason: reason), .keep(reason: reason))
            return .buffered(bytes: bytes)
        }
        guard let ringInput else {
            noteRing?(.skip(reason: "unavailable"), .keep(reason: "unavailable"))
            return .buffered(bytes: bytes)
        }
        // C11-712: an unknown turn is this gate's finding; the ring then needs a screen that shows the agent idle.
        var input = ringInput(false)
        input.turnUnknown = turnUnknown(promptGate, input: input)
        if MailboxDoorbell.needsPrompt(input) {
            input = ringInput(true)
            input.turnUnknown = turnUnknown(promptGate, input: input)
        }
        let ring = MailboxDoorbell.decide(input)
        let effect = MailboxDoorbell.arrival(for: ring)
        noteRing?(ring, effect)
        switch effect {
        case .keep:
            return .buffered(bytes: bytes)
        case .ring, .deferRing:
            return .doorbell(bytes: bytes, effect: effect)
        }
    }

    /// A live journal in a working or blocked phase: the harness says a turn
    /// is in progress, however long it has been quiet. A restored or ended
    /// row says nothing about the process running now.
    static func journalTurnOpen(_ snapshot: JournalSnapshot?) -> Bool {
        guard let snapshot, !snapshot.isHistorical else { return false }
        return snapshot.phase == .working || snapshot.phase == .blocked
    }

    /// C11-751: a live journal that is blocked on a question or a plan
    /// review: the agent has that dialog open and is waiting for the
    /// operator's answer. Anything typed then lands in the dialog, so the
    /// mail holds as `dialog` on the journal's word alone, before any screen
    /// is read and whatever the turn clock says. The journal learns of the
    /// dialog from the tool call that opens it (Claude Code's `PreToolUse`
    /// for `AskUserQuestion` and `ExitPlanMode`) and of its end from the
    /// answer's own hook, the end of its turn, or the agent's next turn. A row
    /// that is not live (restored and not confirmed since, or left unconfirmed
    /// by an interrupt) holds nothing here: the screen read then decides.
    ///
    /// A permission prompt is not named here. No hook reports its answer, so
    /// the journal keeps an approved tool blocked until its turn ends; that
    /// wait is a turn in progress (`journalTurnOpen`, which refuses the ring's
    /// line and its Return the same way), and its prompt is named `dialog` by
    /// the screen read while it is on screen.
    static func journalAskOpen(_ snapshot: JournalSnapshot?) -> Bool {
        guard let snapshot, !snapshot.isHistorical, snapshot.phase == .blocked else { return false }
        return snapshot.reason == .question || snapshot.reason == .planReview
    }

    /// C11-796: a session comes back to its panel with its turn ended and a prompt queued in it
    /// (`ClaudeQueuedPrompt`). Its end was recorded while another session held the panel, so no boundary carried
    /// it to the gate, and that other session's own turn end may have left the gate open. The end applies now,
    /// once: Claude may already be in the queued prompt's turn. True when it was applied.
    static func applyQueuedEndOnReturn(state: MailboxStdinBufferStore, surfaceId: UUID,
                                       previous: JournalOwner?, snapshot: JournalSnapshot?) -> Bool {
        guard let snapshot, !snapshot.isHistorical, snapshot.phase == .idle, previous != snapshot.owner,
              let queuedAt = ClaudeQueuedPrompt.queuedAt(snapshot) else { return false }
        state.buffer.noteTurnEndedWithQueuedPrompt(surfaceId: surfaceId, queuedAt: queuedAt,
            endedAt: Date(timeIntervalSince1970: Double(snapshot.sinceMs) / 1000))
        return true
    }

    /// Codex can publish `turn_aborted` and the following `task_started` as
    /// separate events. Hold a doorbell through that brief idle transition.
    static func journalInterruptionSettling(_ snapshot: JournalSnapshot?, now: Date) -> Bool {
        guard let snapshot, snapshot.owner.agentKind == "codex",
              snapshot.adapter == .codexTranscript, !snapshot.isHistorical,
              snapshot.phase == .idle, snapshot.turnOutcome == "interrupted" else { return false }
        let ageMs = Int64(now.timeIntervalSince1970 * 1_000) - snapshot.observedAtMs
        return ageMs >= 0 && ageMs < 1_000
    }

    /// The decay deadline when only an unsupported working edge or submit
    /// closes the gate. Nil when the gate is closed for any other reason (a
    /// live journal turn, a panel that is not an agent's) and the next edge
    /// reopens it.
    static func heldUntil(state: MailboxStdinBufferStore, surfaceId: UUID, gate: Gate) -> Date? {
        guard gate.ownsTerminal, !gate.journalTurnOpen,
              state.buffer.isAgent(surfaceId: surfaceId, isAgentKind: gate.isAgentKind),
              state.buffer.agentTurn(surfaceId: surfaceId)?.atPrompt != true,
              let deadline = state.buffer.workingDecayDeadline(surfaceId: surfaceId),
              gate.now < deadline else { return nil }
        return deadline
    }

    /// C11H-237: why a closed gate holds an agent's mail, for the dispatch
    /// row, `mailbox status` and `fleet`. `journal_turn`: the journal shows a
    /// turn in progress since `since`. `working_edge`: a working edge or
    /// submit with no journal turn behind it, still inside its decay window.
    struct GateHold: Equatable {
        let code: String
        let since: Date?

        /// The causes a closed gate names.
        static let codes: Set<String> = ["journal_turn", "working_edge", "core_working"]
    }

    static func gateHold(state: MailboxStdinBufferStore, surfaceId: UUID, gate: Gate,
                         journalSince: Date?) -> GateHold? {
        guard closedGateReason(state: state, surfaceId: surfaceId, gate: gate) == "gate_closed",
              state.buffer.agentTurn(surfaceId: surfaceId)?.atPrompt != true else { return nil }
        if gate.journalTurnOpen { return GateHold(code: "journal_turn", since: journalSince) }
        if let deadline = state.buffer.workingDecayDeadline(surfaceId: surfaceId), gate.now < deadline {
            return GateHold(code: "working_edge",
                            since: deadline.addingTimeInterval(-MailboxStdinBuffer.unsupportedWorkingDecay))
        }
        if gate.remoteCoreWorking { return GateHold(code: "core_working", since: gate.remoteCoreWorkingSince) }
        return nil
    }

    static func closedGateReason(state: MailboxStdinBufferStore, surfaceId: UUID, gate: Gate) -> String {
        guard gate.panelPresent else { return "target_gone" }
        guard state.buffer.isAgent(surfaceId: surfaceId, isAgentKind: gate.isAgentKind) else { return "not_agent" }
        guard gate.ownsTerminal else { return gate.ownershipPending ? "agent_unconfirmed" : "agent_not_foreground" }
        // C11-751: a turn stopped on a dialog is held under the dialog's name, not as a turn in progress.
        if gate.journalAskOpen { return MailboxDoorbell.dialogHold }
        return "gate_closed"
    }

    /// C11-712: nothing reports where the agent's turn is. A panel with no screen is rung only on hc's own word
    /// that its agent is idle, which is such a report, so its turn is never unknown here.
    static func turnUnknown(_ gate: MailboxStdinBuffer.PromptGate, input: MailboxDoorbell.Input) -> Bool {
        gate == .unknown && !input.headless
    }

    /// The inbox stat is asynchronous. Re-read the live gate and composer
    /// before a typed paste, including when the terminal moved during that hop.
    /// This invocation owns the reservation, not permission to bypass a draft.
    static func typedDecision(state: MailboxStdinBufferStore, surfaceId: UUID,
                              gate: Gate, input: MailboxDoorbell.Input) -> MailboxDoorbell.Decision {
        guard gate.panelPresent else { return .skip(reason: "target_gone") }
        guard !gate.inputTransactionActive else { return .skip(reason: "input_transaction") }
        let promptGate = state.buffer.promptGate(surfaceId: surfaceId, isAgentKind: gate.isAgentKind,
                agentOwnsTerminal: gate.ownsTerminal, journalTurnOpen: gate.journalTurnOpen,
                remoteCoreWorking: gate.remoteCoreWorking, now: gate.now)
        guard promptGate != .closed else {
            return .skip(reason: closedGateReason(state: state, surfaceId: surfaceId, gate: gate))
        }
        var current = input
        current.inFlight = false
        current.nativeRoute = false
        // C11-712: the last check before any byte. An unknown turn types only into a screen read as idle.
        current.turnUnknown = turnUnknown(promptGate, input: current)
        return MailboxDoorbell.decide(current)
    }
}

/// Who the kernel says is reading a terminal. The mailbox push types into an
/// agent tab only while the agent's own process group is the foreground
/// process group of the agent's controlling terminal, and that terminal is
/// the tab's. One `sysctl(KERN_PROC_PID)` per check; no file I/O.
enum MailboxAgentForeground {

    /// The fields of `kinfo_proc` the check needs.
    struct ProcessTerminalInfo: Equatable {
        /// The process's own process group.
        let processGroup: pid_t
        /// The foreground process group of its controlling terminal.
        let terminalForegroundGroup: pid_t
        /// Its controlling terminal (`NODEV` when it has none).
        let terminalDevice: dev_t
        let isZombie: Bool
        /// Process start time in microseconds since the epoch.
        var startTime: UInt64 = 0
        /// Kernel parent PID, used to authenticate native mailbox sidecars.
        var parentPID: pid_t = 0
    }

    /// Pure decision. Fails closed on a missing process, a different process
    /// reusing the registered PID (start time mismatch), a zombie, no
    /// controlling terminal, a non-foreground group, a tab tty c11 does not
    /// know (nil) or that differs from the agent's, and a terminal in
    /// canonical (line) mode. An interactive TUI waiting for input holds its
    /// tty non-canonical; a print or one-shot run leaves it canonical, and
    /// anything typed there would be read by the shell after it exits. That
    /// last check needs no argv parsing, so it covers every one-shot form a
    /// wrapper does not recognize. `terminalIsCanonical` nil (unreadable)
    /// fails closed too.
    static func agentOwnsTerminal(
        _ info: ProcessTerminalInfo?,
        expectedStartTime: UInt64?,
        panelTerminalDevice: dev_t?,
        terminalIsCanonical: Bool?
    ) -> Bool {
        guard let info, !info.isZombie,
              // Still the process that registered, not a later PID reuse.
              let expectedStartTime, info.startTime == expectedStartTime,
              info.terminalDevice != -1,  // NODEV: no controlling terminal
              info.processGroup > 0,
              info.terminalForegroundGroup == info.processGroup,
              let panelTerminalDevice, panelTerminalDevice == info.terminalDevice,
              terminalIsCanonical == false else { return false }
        return true
    }

    /// Whether the terminal at `path` is in canonical (line) mode, read with
    /// `tcgetattr` on a non-blocking, non-controlling read-only descriptor.
    /// `nil` when it cannot be opened or read.
    static func terminalIsCanonical(path: String) -> Bool? {
        let fd = open(path, O_RDONLY | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var attrs = termios()
        guard tcgetattr(fd, &attrs) == 0 else { return nil }
        return (attrs.c_lflag & tcflag_t(ICANON)) != 0
    }

    /// Live read for `pid`, or nil when the process does not exist.
    static func processTerminalInfo(pid: pid_t) -> ProcessTerminalInfo? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return ProcessTerminalInfo(
            processGroup: info.kp_eproc.e_pgid,
            terminalForegroundGroup: info.kp_eproc.e_tpgid,
            terminalDevice: info.kp_eproc.e_tdev,
            isZombie: Int32(info.kp_proc.p_stat) == SZOMB,
            startTime: UInt64(info.kp_proc.p_starttime.tv_sec) * 1_000_000
                + UInt64(info.kp_proc.p_starttime.tv_usec),
            parentPID: info.kp_eproc.e_ppid
        )
    }

    /// The kernel reads the ownership check makes. Production reads the live
    /// kernel; a logic test supplies fixed facts, because a host test never
    /// owns a real terminal.
    struct Kernel {
        var processInfo: (pid_t) -> ProcessTerminalInfo?
        var ttyDevice: (String) -> dev_t?
        var isCanonical: (String) -> Bool?

        static var live: Kernel {
            Kernel(
                processInfo: { MailboxAgentForeground.processTerminalInfo(pid: $0) },
                ttyDevice: { TerminalPIDResolver.ttyDevice(for: $0) },
                isCanonical: { MailboxAgentForeground.terminalIsCanonical(path: $0) }
            )
        }
    }

    /// Live check for a registered agent process against the tab's tty name. A tab
    /// whose tty c11 has not been told (no shell-integration `report_tty`)
    /// cannot be verified and never receives a push.
    static func agentOwnsTerminal(process: MailboxStdinBuffer.AgentProcess?, panelTTYName: String?,
                                  kernel: Kernel = .live) -> Bool {
        guard let process, let panelTTYName else { return false }
        let path = panelTTYName.hasPrefix("/") ? panelTTYName : "/dev/\(panelTTYName)"
        guard let panelDevice = kernel.ttyDevice(path) else { return false }
        let info = kernel.processInfo(process.pid)
        // The process checks first: the termios read opens the device.
        guard agentOwnsTerminal(
            info, expectedStartTime: process.startTime,
            panelTerminalDevice: panelDevice, terminalIsCanonical: false
        ) else { return false }
        return agentOwnsTerminal(
            info, expectedStartTime: process.startTime,
            panelTerminalDevice: panelDevice, terminalIsCanonical: kernel.isCanonical(path)
        )
    }
}

/// C11H-238: what one ownership probe for a local hc agent answers for.
/// The probe (`HCLocalOwnershipVerdict.probe`) is repeated only when one of
/// these changed: hc's foreground pid, the tty, or the agent process the
/// doorbell holds (pid and start time).
struct HCLocalOwnershipKey: Equatable {
    let foregroundPID: Int32?
    /// The tty the panel's shell or agent recovery reported (ownership is
    /// checked against it).
    let knownTTY: String?
    /// The tty a relearn would use: the known one, else hc's record.
    let relearnTTY: String?
    let process: MailboxStdinBuffer.AgentProcess?

    init(foregroundPID: Int32?, knownTTY: String?, relearnTTY: String?, process: MailboxStdinBuffer.AgentProcess?) {
        self.foregroundPID = foregroundPID; self.knownTTY = knownTTY; self.relearnTTY = relearnTTY; self.process = process
    }

    init(record: HCTerminalRecord, knownTTY: String?, process: MailboxStdinBuffer.AgentProcess?) {
        let known = knownTTY.flatMap { $0.isEmpty ? nil : $0 }
        self.init(foregroundPID: record.foreground?.pid, knownTTY: known,
                  relearnTTY: known ?? record.tty.flatMap { $0.isEmpty ? nil : $0 }, process: process)
    }
}

/// The kernel's answer for one key. Computed off main.
struct HCLocalOwnershipVerdict: Equatable {
    /// The agent process the doorbell already holds owns the terminal.
    let ownsCurrent: Bool
    /// hc's foreground process, when the kernel agrees it is the foreground
    /// of that tty (the relearn candidate).
    let candidate: MailboxStdinBuffer.AgentProcess?
    /// The candidate passes the full ownership check on the relearn tty.
    let candidateOwns: Bool

    /// The probes themselves (`sysctl`, `stat`, `open` plus `tcgetattr`), pure
    /// over `kernel` and safe on any thread.
    static func probe(_ key: HCLocalOwnershipKey, kernel: MailboxAgentForeground.Kernel) -> HCLocalOwnershipVerdict {
        if MailboxAgentForeground.agentOwnsTerminal(process: key.process, panelTTYName: key.knownTTY, kernel: kernel) {
            return HCLocalOwnershipVerdict(ownsCurrent: true, candidate: nil, candidateOwns: false)
        }
        guard let pid = key.foregroundPID, pid > 0, let tty = key.relearnTTY,
              let candidate = Workspace.hcLocalAgentProcess(pid: pid, info: kernel.processInfo(pid),
                                                            ttyDevice: kernel.ttyDevice(tty)) else {
            return HCLocalOwnershipVerdict(ownsCurrent: false, candidate: nil, candidateOwns: false)
        }
        return HCLocalOwnershipVerdict(ownsCurrent: false, candidate: candidate,
            candidateOwns: MailboxAgentForeground.agentOwnsTerminal(process: candidate, panelTTYName: tty, kernel: kernel))
    }
}

/// C11H-238: when a local hc agent panel's ownership is probed, and which
/// answer counts. A probe that found an owner is not repeated while its key
/// holds; one that found none is repeated on a changed record at most every
/// `minimumInterval`, and on its own after each of `retryDelays`. Only the
/// newest probe's answer is applied, and only while its key is still current.
/// The doorbell's ring checks the live kernel itself, so nothing here ever
/// authorizes typing.
struct HCLocalOwnershipTracker {
    struct Probe {
        var key: HCLocalOwnershipKey
        /// The newest hc record noted for the panel.
        var record: HCTerminalRecord
        var generation: UInt64
        var owned: Bool?
        var inFlight: Bool
        var probedAt: Date
        var retries: Int
        /// The last applied answer for this key (survives a new probe of it).
        var confirmed = false
    }

    enum Acceptance: Equatable {
        /// An older probe's answer, or the panel is gone: ignore it.
        case dropped
        /// The newest probe, but what it answered for changed meanwhile:
        /// probe the current state instead.
        case stale(HCTerminalRecord)
        /// Apply it.
        case current(HCLocalOwnershipKey, HCTerminalRecord)
    }

    static let retryDelays: [TimeInterval] = [1, 2, 4, 8, 16, 32]
    static let minimumInterval: TimeInterval = 2

    private(set) var probes: [UUID: Probe] = [:]
    private var generation: UInt64 = 0

    /// A probe generation to start now, or nil when the last probe answers.
    mutating func observe(panel: UUID, key: HCLocalOwnershipKey, record: HCTerminalRecord,
                          now: Date, force: Bool) -> UInt64? {
        if !force, var last = probes[panel], last.key == key {
            last.record = record
            probes[panel] = last
            if last.inFlight || last.owned == true { return nil }
            if now.timeIntervalSince(last.probedAt) < Self.minimumInterval { return nil }
        }
        generation &+= 1
        let same = probes[panel].map { $0.key == key } ?? false
        probes[panel] = Probe(key: key, record: record, generation: generation, owned: nil, inFlight: true,
                              probedAt: now, retries: same ? probes[panel]!.retries : 0,
                              confirmed: same ? probes[panel]!.confirmed : false)
        return generation
    }

    mutating func accept(panel: UUID, generation: UInt64,
                         currentKey: (HCTerminalRecord) -> HCLocalOwnershipKey) -> Acceptance {
        guard var probe = probes[panel], probe.generation == generation else { return .dropped }
        guard currentKey(probe.record) == probe.key else {
            probe.inFlight = false
            probes[panel] = probe
            return .stale(probe.record)
        }
        return .current(probe.key, probe.record)
    }

    /// True when the last applied answer for the panel's current key was an owner.
    func isConfirmed(panel: UUID) -> Bool { probes[panel]?.confirmed ?? false }

    /// Records the applied answer under the key it leaves behind (a relearn
    /// changes the held process). Returns a delay to probe again after, while
    /// no owner was found.
    mutating func settle(panel: UUID, key: HCLocalOwnershipKey, owned: Bool) -> TimeInterval? {
        guard var probe = probes[panel] else { return nil }
        probe.key = key
        probe.owned = owned
        probe.confirmed = owned
        probe.inFlight = false
        var delay: TimeInterval?
        if owned {
            probe.retries = 0
        } else if probe.retries < Self.retryDelays.count {
            delay = Self.retryDelays[probe.retries]
            probe.retries += 1
        }
        probes[panel] = probe
        return delay
    }

    /// The record to probe again for, if a scheduled retry still applies.
    func retryRecord(panel: UUID, key: HCLocalOwnershipKey) -> HCTerminalRecord? {
        guard let probe = probes[panel], probe.key == key, probe.owned == false, !probe.inFlight else { return nil }
        return probe.record
    }

    mutating func forget(panel: UUID) { probes.removeValue(forKey: panel) }

    mutating func prune(keeping panels: Set<UUID>) {
        probes = probes.filter { panels.contains($0.key) }
    }
}

/// C11-407. A socket Return on a composer that holds nothing to submit
/// (empty, or only a suggestion, by the panel's own reader) starts no turn,
/// but it is recorded as a submit and closes the ring gate. The socket
/// path reads the composer before the Return, which is not the operator's
/// typing path, and looks again after `settle`: an unchanged composer and no
/// agent report in between mean no turn started, so that submit is taken
/// back. The operator's own Return is read only for an agent at its prompt
/// (`Workspace.noteOperatorReturnKey`).
enum MailboxNoOpReturn {
    /// How long after the Return the composer is read again. A real submit
    /// clears or changes it within a frame or two.
    static let settle: TimeInterval = 1.0

    struct Probe: Equatable {
        let region: PromptRegionSnapshot
        let mark: MailboxStdinBuffer.NoOpReturnMark
    }

    struct Read: Equatable {
        let state: PromptInputState
        let probe: Probe?
    }

    /// A composer a Return cannot submit from.
    static func admits(_ state: PromptInputState) -> Bool {
        state == .empty || state == .suggestion
    }

    /// A bare socket Return waits for the paste-settle delay. Suppress it when
    /// the operator typed after dispatch, or when the dispatch-time read
    /// admitted the Return and a successful fresh read now sees a draft. Busy,
    /// failed, and unknown reads preserve the existing Return.
    static func shouldSubmitDelayedReturn(
        operatorInputAtDispatch: Date?,
        operatorInputAtReturn: Date?,
        dispatchState: PromptInputState?,
        freshState: PromptInputState?,
        generationIsCurrent: Bool = true
    ) -> Bool {
        guard generationIsCurrent else { return false }
        guard operatorInputAtDispatch == operatorInputAtReturn else { return false }
        let dispatchAdmittedReturn = dispatchState.map { admits($0) } ?? false
        return !(dispatchAdmittedReturn && freshState == .draft)
    }

    /// The Return changed nothing on screen: the same complete capture, cell
    /// for cell, with the cursor where it was. Any change keeps the submit.
    static func unchanged(before: PromptRegionSnapshot, after: PromptRegionSnapshot) -> Bool {
        before.complete && after.complete && before == after
    }

    /// Take the submit back only when the composer still reads empty or a
    /// suggestion, nothing on screen changed, and the journal shows no turn.
    static func shouldRetract(
        probe: Probe,
        after: PromptRegionSnapshot?,
        afterState: PromptInputState?,
        journalTurnOpen: Bool
    ) -> Bool {
        guard !journalTurnOpen, let after, let afterState, admits(afterState) else { return false }
        return unchanged(before: probe.region, after: after)
    }
}
