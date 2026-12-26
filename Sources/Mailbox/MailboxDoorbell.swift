import Foundation
import os

/// Whether to type the one-line mailbox invitation.
///
/// The stdin gate decides the moment (an open agent prompt, including the
/// quiet-window recheck). This type decides whether that moment may type.
/// It never asks for a `<c11-msg>` paste. The AppKit side fills `Input` and
/// performs the effect. It does not activate the app or change focus.
enum MailboxDoorbell {
    /// Focused panel: an operator key newer than this waits out the rest of
    /// the window. A key exactly this old does not defer.
    static let quietWindow: TimeInterval = 3
    /// Ring attempts older than this no longer count toward `rateCap`.
    /// An attempt exactly this old has expired.
    static let rateWindow: TimeInterval = 600
    /// Runaway guard. Once-per-idle already stops a second ring in one turn,
    /// so this only catches a panel that keeps submitting the line.
    static let rateCap = 20
    /// An idle period no edge closes after its ring (a harness that reports
    /// no turn edges, or only turn ends whose start nothing recorded) would
    /// hold every later envelope once-per-idle. There it holds only this long
    /// after the last ring; then mail no ring has covered may ring again
    /// (C11-555, C11H-163).
    static let turnlessReringInterval: TimeInterval = 300
    /// Typed into the agent. Not chrome, so it is not localized.
    static let text = "c11 mail waiting: run c11 mailbox recv --ack"
    /// The hold mail waits under while the agent has a dialog open: the journal's word
    /// (`MailboxStdinDelivery.journalAskOpen`) or a screen that shows one.
    static let dialogHold = "dialog"

    enum Decision: Equatable {
        case ring
        /// Not an attempt. `after` is the remaining quiet time.
        case deferRing(after: TimeInterval)
        case skip(reason: String)
    }

    /// What to do with the entry that was just enqueued. There is no paste.
    enum Arrival: Equatable {
        case ring
        case deferRing(TimeInterval)
        /// Leave the entry queued. Nothing is typed.
        case keep(reason: String)
    }

    struct Input: Equatable {
        var hasUnread: Bool = true
        var stdinDelivery: Bool = true
        var optedOut: Bool = false
        var inFlight: Bool = false
        /// Native routes never inspect or edit the composer.
        var nativeRoute: Bool = false
        /// Read by callers. Suppression is never a skip: a parent is waiting.
        var suppressed: Bool = false
        var rungThisEpoch: Bool = false
        /// No edge has closed the idle period since the last ring, and that
        /// ring is at least `turnlessReringInterval` old. Lifts only the
        /// once-per-idle hold.
        var turnlessReringDue: Bool = false
        var recentAttempts: Int = 0
        var focused: Bool = false
        var operatorKeyAge: TimeInterval? = nil
        /// The panel's text box holds unsent text. That is a draft: the next
        /// submit would splice the doorbell line onto it.
        var textBoxUnsent: Bool = false
        var prompt: PromptInputState? = .empty
        /// A Codex interruption and its next task start can land on separate
        /// main hops. Recheck after the short transition window before typing.
        var journalInterruptionSettling: Bool = false
        var epoch: String = ""
        var now: Date = Date(timeIntervalSince1970: 0)
        /// Unread envelope ids. Empty means the caller did not name them, and
        /// a ring is not treated as already covered.
        var unreadIds: Set<String> = []
        /// Ids a submitted ring already covered.
        var coveredIds: Set<String> = []
        /// A refused Return may have left the doorbell line in the composer.
        var strandedPending: Bool = false
        /// C11H-304: the terminal has no screen (an hc terminal running headless, as a hidden workspace's panels
        /// are after a relaunch). hc's status and a read of hc's paint stand in for the screen (`MailboxHeadlessPrompt`).
        var headless: Bool = false
        /// C11H-304: why the panel with no screen is held instead of rung (`MailboxHeadlessHold`).
        var headlessHold: String? = nil
        /// C11H-304: a headless ring in this idle period was not confirmed, so its line may sit in the composer.
        var headlessStranded: Bool = false
        /// C11-710: the panel's input is paused (an interrupted write latched it). Nothing can be typed until
        /// the pause lifts, so this is the hold, whatever the composer shows.
        var inputPaused: Bool = false
        /// C11-710: a fresh ring's line went out and its Return did not (`Ledger.withheldLine`). The line may
        /// not be drawn yet, so the looks of that idle period keep reading the composer (C11-748).
        var withheldLine: Bool = false
        /// C11-748: Returns pressed in a row on a line already in the composer that the agent did not take
        /// (`Ledger.strandedReturnsNotTaken`).
        var strandedReturns: Int = 0
        /// C11-748: another writer's input went to the panel after c11's line and the panel has not been quiet
        /// since, or some is on its way. Its text may not be drawn yet, so no Return is pressed.
        var othersUnsettled: Bool = false
        /// C11-748: how long ago this idle period's ring started. Nil when it was not rung.
        var sinceRing: TimeInterval? = nil
        /// C11-748: what is left of the quiet window when the operator has touched the panel since c11's line
        /// went out (`MailboxDoorbellSequence.operatorSettle`). Unlike the ring's own quiet window it does not
        /// ask whether the panel is focused: keys typed before the operator clicked away may not be drawn yet.
        var operatorSettle: TimeInterval? = nil
        /// C11-748: c11 pressed its clear key on this line and could not confirm the clear
        /// (`Ledger.clearUnconfirmed`). No Return is pressed on it.
        var clearUnconfirmed: Bool = false
        /// C11-712: no report says where the agent's turn is (`MailboxStdinBuffer.PromptGate.unknown`): no
        /// at-prompt edge, no journal turn, and any working edge has decayed. An empty composer is not
        /// enough then, because a working Claude Code or Codex shows one too. Set by the gate's reader.
        var turnUnknown: Bool = false
        /// C11-712: what the screen read says about a live turn. Nil when it was not read.
        var idleScreen: MailboxIdleScreen.Verdict? = nil
        /// C11-751: the journal holds a dialog open for this agent (`MailboxStdinDelivery.journalAskOpen`).
        /// Nothing is typed until it is answered, whatever the composer shows.
        var journalAsk: Bool = false

        static let absent = Input(hasUnread: false, prompt: nil)
    }

    /// Per-panel ring memory. Mark the epoch when an attempt starts, including
    /// a failed paste, so the same idle period is not retried.
    struct Ledger: Equatable {
        var epoch: String?
        var rungEpoch: String?
        /// When `rungEpoch` was last marked.
        var rungAt: Date?
        var inFlight = false
        var attempts: [Date] = []
        /// Envelopes a submitted ring covered. Later idle edges do not ring
        /// while every unread id is in this set.
        var coveredIds: Set<String> = []
        var draftWatch: MailboxDoorbellSequence.DraftWatch?
        /// C11H-327: the held series the last ring decision replaced. A headless ring refused before its text
        /// continues it, so a refusal that persists looks again on the series' own backoff (5, 15, 30, then 60 s)
        /// instead of starting over at 5 s after every refused ring.
        var seriesBeforeRing: MailboxDoorbellSequence.DraftWatch?
        /// Set when a Return was refused after the line was typed. Cleared by
        /// a submit, or by a look that finds the composer without the line.
        var strandedPending = false
        /// C11H-304: the idle period of a headless ring that was not confirmed. No screen can clear it; the
        /// agent's next turn edge opens a new period, which ends the hold.
        var headlessStrandedEpoch: String?
        /// C11-710: recoveries of a withheld doorbell Return since the last submitted ring. At
        /// `MailboxDoorbellRecovery.limit` the next withheld Return keeps its pause.
        var withheldRecoveries = 0
        /// C11-710: a fresh ring's line went out and its Return did not: c11 withheld the Return, or the write
        /// was interrupted. The line may sit in the composer, drawn or not yet. Set while a fresh ring's write
        /// is under way, so a panel that moves workspaces mid-write carries it. It ends when a fresh ring's
        /// Return is written (that ring's own check read the composer empty first), when the recovery confirms
        /// its clear, or with a submitted ring. No single screen read ends it: a read can come before the agent
        /// has drawn the line. C11-748: the mark keeps the looks of that idle period reading the composer, and
        /// a look that reads exactly the line presses Return on it like any stranded line.
        var withheldLine = false
        /// C11-748: Returns pressed in a row on a line already in the composer that the agent did not take. At
        /// `MailboxDoorbellRecovery.returnLimit` no more are pressed (`MailboxDoorbellRecovery.unrecoveredHold`).
        /// It starts again with a submitted ring, a confirmed clear, or a fresh ring's line going out (its
        /// write checks the composer empty first). No read of the screen starts it again: one look that lands
        /// mid-redraw would otherwise renew the three Returns for good.
        var strandedReturnsNotTaken = 0
        /// C11-748: c11 pressed its clear key on the line and no look confirmed the composer empty (the clear
        /// is unconfirmed, or someone typed after it). The screen may still show a line the agent has already
        /// dropped, so no look presses Return on it: a Return into the emptied composer would read as taken.
        /// The hold is `MailboxDoorbellRecovery.unrecoveredHold` while the composer still reads as the line.
        /// It ends as the count above does.
        var clearUnconfirmed = false
        /// C11-748: the operator's key and input stamps as they stood before c11's line went out. Nil when this
        /// c11 has no record of the line's write.
        var lineStamps: LineStamps?

        struct LineStamps: Equatable {
            var keyAt: Date?
            var inputAt: Date?
        }
        /// C11-748: other writers' input as counted when c11's line went out, or when a look last saw the count
        /// move (`MailboxDoorbellSequence.othersSettle`).
        var othersNote: OthersNote?

        struct OthersNote: Equatable {
            var count: UInt64
            /// When a look saw the count move. Nil: nobody else has written since c11's own line.
            var movedAt: Date?
        }

        func rung(in epoch: String) -> Bool { rungEpoch == epoch }

        func rings(at now: Date) -> Int {
            attempts.reduce(into: 0) { count, attempt in
                if now.timeIntervalSince(attempt) < MailboxDoorbell.rateWindow {
                    count += 1
                }
            }
        }

        /// Hold a second ring off while this one's inbox check is in flight.
        /// Does not consume the idle period.
        mutating func reserve() {
            inFlight = true
        }

        mutating func beginAttempt(at now: Date, epoch: String) {
            inFlight = true
            self.epoch = epoch
            rungEpoch = epoch
            rungAt = now
            attempts.append(now)
            attempts.removeAll { now.timeIntervalSince($0) >= MailboxDoorbell.rateWindow }
        }

        /// C11-748: a fresh ring's line has gone out. Every write before it checked the composer empty, so
        /// what was counted against an older line ends here, and not before: an attempt refused with no byte
        /// written leaves an older line, and its count, where they were.
        mutating func noteFreshLineWritten() {
            strandedReturnsNotTaken = 0
            clearUnconfirmed = false
        }

        mutating func endAttempt() {
            inFlight = false
        }

        /// C11H-306: an attempt that put no byte in front of the agent (a check refused it before its text). It was
        /// charged when it started; this gives the idle period and its place under the cap back exactly, so a
        /// later look can ring without a turn edge.
        mutating func refundAttempt(at started: Date, epoch: String, priorRungEpoch: String?, priorRungAt: Date?) {
            refundIdlePeriod(at: started, epoch: epoch, priorRungEpoch: priorRungEpoch, priorRungAt: priorRungAt)
            if let index = attempts.lastIndex(of: started) { attempts.remove(at: index) }
        }

        /// C11H-327: an attempt the read admitted but the input refused before its text (a latched input fault, no
        /// attachment): no byte reached the agent, so the idle period comes back and a later look can ring without
        /// a turn edge, but the attempt keeps its place under the cap. A refusal that persists is capped like any
        /// ring rather than retried with a clean slate each time.
        mutating func refundIdlePeriod(at started: Date, epoch: String, priorRungEpoch: String?, priorRungAt: Date?) {
            if rungEpoch == epoch, rungAt == started {
                rungEpoch = priorRungEpoch
                rungAt = priorRungAt
            }
        }

        /// A Return pressed on a stranded line. It counts toward the cap like
        /// a ring. A Return refused before the key typed nothing and does not.
        mutating func recordStrandedReturn(at now: Date, epoch: String) {
            self.epoch = epoch
            rungEpoch = epoch
            rungAt = now
            attempts.append(now)
            attempts.removeAll { now.timeIntervalSince($0) >= MailboxDoorbell.rateWindow }
        }

        /// C11-748: a Return pressed on a stranded line that the agent did not take: the cap's count, and one
        /// more toward `MailboxDoorbellRecovery.returnLimit`.
        mutating func recordStrandedReturnNotTaken(at now: Date, epoch: String) {
            recordStrandedReturn(at: now, epoch: epoch)
            strandedPending = true
            strandedReturnsNotTaken += 1
        }
    }

    struct Ledgers: Equatable {
        private var bySurface: [UUID: Ledger] = [:]

        var surfaceIds: Set<UUID> { Set(bySurface.keys) }

        func ledger(for surfaceId: UUID) -> Ledger {
            bySurface[surfaceId] ?? Ledger()
        }

        mutating func update(surfaceId: UUID, _ body: (inout Ledger) -> Void) {
            var ledger = bySurface[surfaceId] ?? Ledger()
            body(&ledger)
            bySurface[surfaceId] = ledger
        }

        /// No-op when the panel was already forgotten, so a late paste
        /// callback does not recreate the ledger.
        mutating func endAttemptIfPresent(surfaceId: UUID) {
            guard var ledger = bySurface[surfaceId] else { return }
            ledger.endAttempt()
            bySurface[surfaceId] = ledger
        }

        mutating func remove(_ surfaceId: UUID) {
            bySurface.removeValue(forKey: surfaceId)
        }

        mutating func retainOnly(surfaceIds: Set<UUID>) {
            bySurface = bySurface.filter { surfaceIds.contains($0.key) }
        }
    }

    /// One idle period is one agent prompt edge. The gate's turn clock, not
    /// the journal phase: a harness that never reports `blocked` still moves
    /// this when its turn does.
    static func promptEpoch(since: Date, atPrompt: Bool) -> String {
        let ms = Int64((since.timeIntervalSince1970 * 1000).rounded())
        return "\(ms)|\(atPrompt ? "prompt" : "turn")"
    }

    static func decide(_ input: Input) -> Decision {
        if !input.hasUnread { return .skip(reason: "no_mail") }
        if !input.stdinDelivery { return .skip(reason: "not_stdin") }
        if input.optedOut { return .skip(reason: "opted_out") }
        if input.inFlight { return .skip(reason: "in_flight") }
        // C11-742: a flag holds no ring, whoever raised it. The draft, dialog, quiet-window and rate checks below
        // protect the operator's input; a ring does not lower the flag, so the ask stays up.
        // C11-710: a paused panel takes no input. Named before any screen read, so the hold says what it is.
        // Mail a submitted ring already covered is not held by it: no ring would type for that mail again.
        if input.inputPaused, !input.nativeRoute,
           !MailboxDoorbellSequence.unreadIsCovered(unreadIds: input.unreadIds, coveredIds: input.coveredIds) {
            return .skip(reason: MailboxDoorbellRecovery.pausedHold)
        }
        // C11-751: an open question or plan review takes what is typed as its answer. The journal knows it is
        // open from the tool call that opened it, so this needs no screen read and comes before every check
        // that reads one. A native route types nothing; mail a ring already covered asks for no ring.
        if input.journalAsk, !input.nativeRoute,
           !MailboxDoorbellSequence.unreadIsCovered(unreadIds: input.unreadIds, coveredIds: input.coveredIds) {
            return .skip(reason: dialogHold)
        }
        // C11H-304: a headless ring that was not confirmed is never typed again in the same idle period. A read
        // of the composer that no longer shows its line, or the agent's next turn, ends the hold (C11H-306).
        if input.headless, input.headlessStranded, !input.nativeRoute,
           !MailboxDoorbellSequence.unreadIsCovered(unreadIds: input.unreadIds, coveredIds: input.coveredIds) {
            return .skip(reason: "stranded")
        }
        if input.rungThisEpoch && !input.turnlessReringDue { return .skip(reason: "once_per_idle") }
        if input.recentAttempts >= rateCap { return .skip(reason: "rate_capped") }
        // Before the screen read. A covered set must not look like an
        // unreadable prompt, and it must not start a draft backoff.
        if MailboxDoorbellSequence.unreadIsCovered(
            unreadIds: input.unreadIds,
            coveredIds: input.coveredIds
        ) {
            return .skip(reason: "already_covered")
        }
        if input.nativeRoute { return .ring }
        if input.textBoxUnsent { return .skip(reason: "draft") }
        if input.focused, let age = input.operatorKeyAge, age < quietWindow {
            let remaining = age >= 0 ? (quietWindow - age) : quietWindow
            return .deferRing(after: remaining)
        }
        if input.journalInterruptionSettling {
            return .deferRing(after: MailboxDoorbellSequence.shortRecheck)
        }
        if let hold = input.headlessHold { return .skip(reason: hold) }
        guard let prompt = input.prompt else { return .skip(reason: "unavailable") }
        if !FeedAnswerPromptCommit.admits(prompt) {
            return .skip(reason: FeedAnswerPromptCommit.refusalReason(prompt))
        }
        // C11-712: with the turn unknown, the line is typed only into a screen that shows the agent idle at
        // its prompt. A live turn on screen, or a screen that cannot say, holds the mail.
        if input.turnUnknown, input.idleScreen != .idle {
            return .skip(reason: MailboxIdleScreen.hold)
        }
        return .ring
    }

    /// A skip leaves the queue. The next idle period can ring. Nothing maps
    /// to a block paste.
    static func arrival(for decision: Decision) -> Arrival {
        switch decision {
        case .ring:
            return .ring
        case .deferRing(let after):
            return .deferRing(after)
        case .skip(let reason):
            return .keep(reason: reason)
        }
    }

    /// True when every check except the prompt would ring, and the prompt
    /// has not been read yet. Callers skip the screen read otherwise.
    static func needsPrompt(_ input: Input) -> Bool {
        guard !input.nativeRoute, input.prompt == nil else { return false }
        var probe = input
        probe.prompt = .empty
        probe.idleScreen = .idle
        if case .ring = decide(probe) { return true }
        return false
    }

}

/// The ring sequence Workspace runs, with the AppKit effects left outside.
/// A test breaks one of these functions and a named probe goes red.
enum MailboxDoorbellSequence {
    /// When to run the ring decision again. `.none` means the next idle edge
    /// is the only later look, or that nothing is waiting.
    enum Rearm: Equatable {
        case none
        case after(TimeInterval)
        case at(Date)
    }

    struct Plan: Equatable {
        var arrival: MailboxDoorbell.Arrival
        var rearm: Rearm
        /// The held-composer backoff after this decision. Nil when this skip
        /// is not a held composer, or when that backoff has not started.
        var draftWatch: DraftWatch?
        /// Set when `rearm` is a look on the held-composer series: `draft`,
        /// `unknown_prompt`, or `stranded` (the composer still holds the
        /// doorbell line). The caller writes one dispatch line for it.
        var relook: String? = nil
    }

    /// One held-composer series, started for a set of unread ids. A draft,
    /// an unreadable prompt, and a stranded doorbell line share it.
    /// `exhausted` means the 10 minute schedule is over. The same ids keep a
    /// 60 second look. A new id, or a new epoch, starts again at 5 seconds.
    struct DraftWatch: Equatable {
        var startedAt: Date
        var steps: Int
        var epoch: String
        /// Unread ids this series started for. A later id is a new series.
        var ids: Set<String>
        var exhausted: Bool
    }

    /// First looks after a held-composer skip, then `draftRecheckInterval`.
    /// Past `draftRecheckBound` the same mail stays on that interval.
    static let draftRecheckDelays: [TimeInterval] = [5, 15, 30]
    static let draftRecheckInterval: TimeInterval = 60
    static let draftRecheckBound: TimeInterval = 600

    /// Captures of a busy renderer before the read is given up.
    static let busyAttempts = 3
    /// Gap between those captures.
    static let busyRetryGap: TimeInterval = 0.075
    /// Later look after a busy read, a failed paste, or an open prompt whose
    /// input transaction is still active.
    static let shortRecheck: TimeInterval = 0.5

    /// Skips that hold mail at an open prompt until the composer changes.
    /// Each looks again on the held-composer series. Nothing else re-arms a
    /// ring there, so without the series the mail waits for the next envelope.
    static let heldComposerReasons: Set<String> = ["draft", "dialog", "unknown_prompt", "stranded",
                                                   MailboxHeadlessHold.notIdle, MailboxHeadlessHold.unread,
                                                   MailboxDoorbellRecovery.pausedHold, MailboxIdleScreen.hold,
                                                   MailboxDoorbellRecovery.unrecoveredHold]

    /// When once-per-idle stops holding a panel whose idle period no edge
    /// has closed since its last ring. The epoch is named by the turn edge
    /// (or the attach), so a ring in the current epoch means nothing has
    /// moved the clock since. Nil when the panel was not rung in this period.
    static func turnlessReringAt(
        ledger: MailboxDoorbell.Ledger,
        epoch: String
    ) -> Date? {
        guard ledger.rung(in: epoch), let rungAt = ledger.rungAt else { return nil }
        return rungAt.addingTimeInterval(MailboxDoorbell.turnlessReringInterval)
    }

    /// The envelope a re-look row names. A held composer names the oldest
    /// unread envelope. A turn-less wait names the oldest one no ring has
    /// covered: that is the mail it is waiting to ring for, and a trace of it
    /// should show why.
    static func relookEntry(
        _ entries: [MailboxStdinBuffer.Entry],
        relook: String,
        coveredIds: Set<String>
    ) -> MailboxStdinBuffer.Entry? {
        // C11-710: a paused panel holds only mail no ring has covered; the row names that mail.
        guard relook == "turnless_idle" || relook == MailboxDoorbellRecovery.pausedHold else { return entries.first }
        return entries.first { !coveredIds.contains($0.id) }
    }

    static func turnlessReringDue(at reringAt: Date?, now: Date) -> Bool {
        guard let reringAt else { return false }
        return now >= reringAt
    }

    static func shouldRetryBusy(tryIndex: Int) -> Bool {
        tryIndex >= 0 && tryIndex + 1 < busyAttempts
    }

    /// True when a submitted ring already covered every unread id. An empty
    /// unread set is not covered: the caller did not name the envelopes.
    static func unreadIsCovered(unreadIds: Set<String>, coveredIds: Set<String>) -> Bool {
        !unreadIds.isEmpty && unreadIds.isSubset(of: coveredIds)
    }

    /// The ids a submitted ring covers: everything unread at submit time.
    static func coveredIds(for unreadIds: Set<String>) -> Set<String> {
        unreadIds
    }

    /// Ids named from the queued envelopes. An empty queue names nothing.
    static func unreadIds(in entries: [MailboxStdinBuffer.Entry]) -> Set<String> {
        Set(entries.map(\.id))
    }

    /// The coverage fields the idle path decides on.
    static func namingUnread(
        _ input: MailboxDoorbell.Input,
        entries: [MailboxStdinBuffer.Entry],
        coveredIds: Set<String>
    ) -> MailboxDoorbell.Input {
        var named = input
        named.unreadIds = unreadIds(in: entries)
        named.coveredIds = coveredIds
        return named
    }

    /// Record a submitted ring. The queue it saw is covered, and the draft
    /// series ends. A failed paste does not call this.
    static func coverAfterSubmit(ledger: inout MailboxDoorbell.Ledger, unread: Set<String>) {
        ledger.coveredIds = coveredIds(for: unread)
        ledger.draftWatch = nil
        ledger.strandedPending = false
        ledger.withheldRecoveries = 0
        ledger.withheldLine = false
        ledger.strandedReturnsNotTaken = 0
        ledger.clearUnconfirmed = false
        ledger.othersNote = nil
        ledger.lineStamps = nil
    }

    /// Nothing still unread ends the series. The next envelope must not
    /// inherit a watch whose mail is already gone.
    static func draftWatchAfterPrune(watch: DraftWatch?, liveIds: Set<String>) -> DraftWatch? {
        liveIds.isEmpty ? nil : watch
    }

    /// True when this series is still about the same turn and the same mail.
    /// An id the watch did not start with is a new series, even past the bound.
    static func draftSeriesContinues(_ watch: DraftWatch, epoch: String, unreadIds: Set<String>) -> Bool {
        watch.epoch == epoch && unreadIds.isSubset(of: watch.ids)
    }

    /// The next look after a plain draft skip. A turn change, or an unread id
    /// this series did not start with, starts again at 5 seconds. The same
    /// mail keeps a 60 second look after the 10 minute schedule.
    static func nextDraftRecheck(
        watch: DraftWatch?,
        epoch: String,
        unreadIds: Set<String> = [],
        now: Date
    ) -> (rearm: Rearm, watch: DraftWatch?) {
        let continues = watch.map { draftSeriesContinues($0, epoch: epoch, unreadIds: unreadIds) } ?? false
        if continues, let watch, watch.exhausted {
            return (.after(draftRecheckInterval), watch)
        }
        var current: DraftWatch
        if continues, let watch {
            current = watch
        } else {
            current = DraftWatch(
                startedAt: now,
                steps: 0,
                epoch: epoch,
                ids: unreadIds,
                exhausted: false
            )
        }
        let gap = current.steps < draftRecheckDelays.count
            ? draftRecheckDelays[current.steps]
            : draftRecheckInterval
        if now.addingTimeInterval(gap).timeIntervalSince(current.startedAt) > draftRecheckBound {
            current.exhausted = true
            return (.after(draftRecheckInterval), current)
        }
        current.steps += 1
        return (.after(gap), current)
    }

    /// `rate_capped` looks again when the oldest attempt leaves the window.
    /// A busy read that has used its captures looks again after `shortRecheck`.
    /// A draft, an unreadable prompt, and a composer that still holds the
    /// doorbell line look again on the held-composer series; this plan never
    /// retypes the line. A covered ring waits for a new envelope.
    /// `once_per_idle` looks again at `turnlessReringAt` while uncovered
    /// mail waits; an edge before then opens a new idle period. Any other keep waits
    /// for a later edge.
    static func plan(
        decision: MailboxDoorbell.Decision,
        attempts: [Date],
        now: Date,
        busyExhausted: Bool,
        strandedDoorbell: Bool,
        draftWatch: DraftWatch? = nil,
        epoch: String = "",
        unreadIds: Set<String> = [],
        coveredIds: Set<String> = [],
        turnlessReringAt: Date? = nil
    ) -> Plan {
        let arrival = MailboxDoorbell.arrival(for: decision)
        let rearm: Rearm
        var watch = draftWatch
        var relook: String?
        switch decision {
        case .deferRing(let after):
            rearm = .after(after)
            watch = nil
        case .skip(let reason) where reason == "rate_capped":
            let live = attempts.filter { now.timeIntervalSince($0) < MailboxDoorbell.rateWindow }
            if let oldest = live.min() {
                rearm = .at(oldest.addingTimeInterval(MailboxDoorbell.rateWindow))
            } else {
                rearm = .after(0)
            }
            watch = nil
        case .skip(let reason) where reason == "once_per_idle":
            // The next idle edge opens a new period and rings. No edge may be
            // coming (a harness with none, or one whose turn start nothing
            // recorded): look again when the hold lifts, while mail no ring
            // covered is waiting.
            if let reringAt = turnlessReringAt, !unreadIds.isEmpty,
               !unreadIsCovered(unreadIds: unreadIds, coveredIds: coveredIds) {
                rearm = .after(max(0, reringAt.timeIntervalSince(now)))
                relook = "turnless_idle"
            } else {
                rearm = .none
            }
            watch = nil
        case .skip(let reason) where reason == "unavailable" && busyExhausted:
            rearm = .after(shortRecheck)
            watch = nil
        case .skip(let reason) where heldComposerReasons.contains(reason):
            let step = nextDraftRecheck(
                watch: draftWatch,
                epoch: epoch,
                unreadIds: unreadIds,
                now: now
            )
            rearm = step.rearm
            watch = step.watch
            relook = reason == "draft" && strandedDoorbell ? "stranded" : reason
        default:
            rearm = .none
            watch = nil
        }
        return Plan(arrival: arrival, rearm: rearm, draftWatch: watch, relook: relook)
    }

    /// Ids from the pre-hop snapshot that are no longer in the inbox root.
    /// An id absent from the snapshot arrived during the hop and stays.
    static func droppedIds(snapshot: [String], stillPending: Set<String>) -> [String] {
        snapshot.filter { !stillPending.contains($0) }
    }

    enum Start: Equatable {
        case type
        case fail(String)
    }

    /// Whether typing may start. A refusal has not used the idle period.
    static func start(
        hasSurface: Bool,
        inputTransactionActive: Bool,
        feedAnswerBegan: Bool
    ) -> Start {
        guard hasSurface, !inputTransactionActive, feedAnswerBegan else {
            return .fail("unavailable")
        }
        return .type
    }

    /// `.type` records the attempt. `.fail` clears the reservation and does
    /// not record one.
    static func apply(start: Start, ledger: inout MailboxDoorbell.Ledger, now: Date, epoch: String) {
        switch start {
        case .type:
            ledger.beginAttempt(at: now, epoch: epoch)
        case .fail:
            ledger.endAttempt()
        }
    }

    /// Nil means submit. The composer compare lives here, against the doorbell
    /// line. A changed composer, a lost row, or a terminal the agent no longer
    /// owns refuses.
    static func preReturn(
        rowIsCurrent: Bool,
        operatorInputUnchanged: Bool,
        agentOwnsTerminal: Bool,
        captured: Bool,
        prompt: PromptInputState?,
        composer: String?,
        journalTurnOpen: Bool = false,
        journalInterruptionSettling: Bool = false
    ) -> FeedAnswerSubmitOutcome? {
        // Codex can report turn_aborted and task_started on separate main
        // hops. A fresh working edge during the paste delay keeps the old
        // doorbell invitation from being submitted into that new turn.
        guard !journalTurnOpen, !journalInterruptionSettling else { return .pastedNotSubmitted }
        if let outcome = FeedAnswerPreReturnCheck.outcome(
            targetIsCurrent: true,
            rowIsCurrent: rowIsCurrent,
            operatorInputUnchanged: operatorInputUnchanged,
            composer: nil
        ) {
            return outcome
        }
        guard captured else { return .pastedNotSubmitted }
        let compared = FeedAnswerComposerCheck.compare(
            state: prompt ?? .unavailable,
            composer: composer,
            expected: MailboxDoorbell.text
        )
        if let outcome = FeedAnswerPreReturnCheck.outcome(
            targetIsCurrent: true,
            rowIsCurrent: true,
            operatorInputUnchanged: true,
            composer: compared
        ) {
            return outcome
        }
        guard agentOwnsTerminal else { return .targetLost }
        return nil
    }

    /// After a paste that did not submit. The caller logs and does not type
    /// again over a line that is still sitting there.
    static func rearmAfterPasteFailure(
        outcome: FeedAnswerSubmitOutcome,
        state: PromptInputState?,
        composer: String?
    ) -> Rearm {
        switch outcome {
        case .targetLost, .submitted:
            return .none
        case .pastedNotSubmitted, .submitUnconfirmed:
            if let state {
                switch state {
                case .draft:
                    guard let composer else { return .none }
                    let compared = FeedAnswerComposerCheck.compare(
                        state: .draft,
                        composer: composer,
                        expected: MailboxDoorbell.text
                    )
                    // `.matches` is the invitation, wrapped or not. `.notVisible`
                    // is a prefix of it still sitting in the composer. An edit
                    // is `.changed` and is not polled.
                    return compared == .changed ? .none : .after(shortRecheck)
                case .empty, .suggestion:
                    return .after(shortRecheck)
                case .dialog, .unknown, .unavailable:
                    return .none
                }
            }
            return .after(shortRecheck)
        }
    }

    /// The ring checks for a doorbell line a refused Return left in the
    /// composer. Once-per-idle guards retyping, and this types nothing, so it
    /// is left out. The prompt read is what finds the line.
    private static func strandedProbe(_ input: MailboxDoorbell.Input) -> MailboxDoorbell.Input {
        var probe = input
        probe.rungThisEpoch = false
        probe.prompt = .empty
        return probe
    }

    /// A look in the idle period whose ring left its line without a taken Return, while the line may still be in
    /// the composer. Once-per-idle would end it with no later look. C11-748: a line whose Return was withheld
    /// (`withheldLine`) counts whatever the last read showed, since a read can come before the agent has drawn it.
    static func isStrandedLook(_ input: MailboxDoorbell.Input) -> Bool {
        !input.nativeRoute && input.rungThisEpoch && (input.strandedPending || input.withheldLine)
    }

    /// True when a stranded look should read the prompt: every other ring
    /// check passes and the prompt has not been read yet.
    static func needsStrandedLook(_ input: MailboxDoorbell.Input) -> Bool {
        guard input.prompt == nil, isStrandedLook(input) else { return false }
        var probe = strandedProbe(input)
        probe.idleScreen = .idle // C11-712: not read yet; the read is what this asks for.
        return MailboxDoorbell.decide(probe) == .ring
    }

    /// Press Return on a stranded doorbell line. Only the whole line, read
    /// back exactly, qualifies; a prefix or an edit stays held. Every other
    /// ring check applies, including the quiet window and the rate cap.
    ///
    /// C11-748: a line whose Return c11's own check withheld qualifies like any other. That check said no to one
    /// moment; this look is a new one, and it reads c11's own line, whole, at an idle prompt. The Return is not
    /// pressed while anyone else's input may be in the composer undrawn (the operator's, `operatorSettle`, or
    /// another writer's, `othersUnsettled`), after a clear key c11 could not confirm (`clearUnconfirmed`), or
    /// once `MailboxDoorbellRecovery.returnLimit` Returns in a row went untaken.
    static func submitsStranded(_ input: MailboxDoorbell.Input, composer: FeedAnswerComposerCheck?) -> Bool {
        guard !input.nativeRoute, composer == .matches, !input.othersUnsettled, input.operatorSettle == nil,
              !input.clearUnconfirmed,
              input.strandedReturns < MailboxDoorbellRecovery.returnLimit else { return false }
        return MailboxDoorbell.decide(strandedProbe(input)) == .ring
    }

    /// C11-748: the line c11 wrote has not shown in the composer yet. A read that finds the composer empty in
    /// the idle period that rang, within `MailboxDoorbellRecovery.lineWait` of the ring, says only that the agent
    /// has not drawn the line: it is looked at again on the held series. Once-per-idle holds the mail for that
    /// long anyway. Past the wait the line is taken as gone, and the mail waits as any rung mail does.
    static func awaitsLine(_ input: MailboxDoorbell.Input) -> Bool {
        input.withheldLine && input.rungThisEpoch && !input.turnlessReringDue
            && (input.sinceRing ?? 0) < MailboxDoorbellRecovery.lineWait
            && (input.prompt == .empty || input.prompt == .suggestion)
    }

    enum Look: Equatable {
        /// Press Return on the line already in the composer.
        case submitStranded
        /// Plan from this decision, as any other look does.
        case decide(MailboxDoorbell.Decision)
    }

    /// One look's decision. `composer` is the doorbell-line compare of a
    /// draft (nil when there is no draft or it was not read). A stranded look
    /// plans from its own checks: a defer, a cap, or a held composer looks
    /// again instead of stopping at once-per-idle.
    static func look(
        _ input: MailboxDoorbell.Input,
        composer: FeedAnswerComposerCheck?,
        busyExhausted: Bool
    ) -> Look {
        if submitsStranded(input, composer: composer) { return .submitStranded }
        if !input.nativeRoute, composer == .matches {
            // C11-748: c11's own line, whole, and every ring check passes, yet no Return goes in at this look.
            // That is never a draft, and never once-per-idle: it is held under its own name and looked at again.
            var checks = strandedProbe(input)
            checks.headlessStranded = false
            if MailboxDoorbell.decide(checks) == .ring {
                // The operator touched the panel after the line went out: their quiet window, focused or not.
                if let wait = input.operatorSettle { return .decide(.deferRing(after: wait)) }
                let spent = input.clearUnconfirmed || input.strandedReturns >= MailboxDoorbellRecovery.returnLimit
                return .decide(.skip(reason: spent ? MailboxDoorbellRecovery.unrecoveredHold : "stranded"))
            }
        }
        guard isStrandedLook(input) else { return .decide(MailboxDoorbell.decide(input)) }
        let probe = MailboxDoorbell.decide(strandedProbe(input))
        guard probe == .ring else { return .decide(probe) }
        if input.prompt == nil, busyExhausted { return .decide(.skip(reason: "unavailable")) }
        if input.prompt == .draft, composer == .notVisible { return .decide(.skip(reason: "draft")) }
        if awaitsLine(input) { return .decide(.skip(reason: "stranded")) }
        // C11-748: a dialog over c11's line, or a prompt that cannot be judged, holds under its own name and is
        // looked at again on the held series. Once-per-idle would park the line for five minutes after the
        // dialog had gone.
        if input.prompt == .dialog || input.prompt == .unknown {
            var named = input
            named.rungThisEpoch = false
            return .decide(MailboxDoorbell.decide(named))
        }
        return .decide(MailboxDoorbell.decide(input))
    }

    /// C11-748: whether another writer's input may sit in the composer undrawn, and the note to keep.
    ///
    /// `counted` is the panel's count of other writers' writes now (nil when c11 cannot count for this panel:
    /// nothing is held on it). `note` is that count as it stood when c11's line went out. While the count has
    /// not moved, every byte since the line is c11's own. Once it moves, another writer's text may follow the
    /// line and not be drawn yet, and a Return would submit it: the panel must then stay quiet for
    /// `MailboxDoorbell.quietWindow` before a read of exactly the line is believed. A line c11 has no note for
    /// (it was typed before this c11 started) waits out one quiet window first.
    static func othersSettle(note: MailboxDoorbell.Ledger.OthersNote?, counted: UInt64?, now: Date)
        -> (note: MailboxDoorbell.Ledger.OthersNote?, unsettled: Bool) {
        guard let counted else { return (note, false) }
        guard let note, note.count == counted else { return (.init(count: counted, movedAt: now), true) }
        guard let movedAt = note.movedAt else { return (note, false) }
        return (note, now.timeIntervalSince(movedAt) < MailboxDoorbell.quietWindow)
    }

    /// C11-748: what is left of the quiet window before a Return may go to c11's line, when the operator may
    /// have typed after it. `atLine` is the operator's stamps as they stood before the line went out; `keyAt`
    /// and `inputAt` are those stamps now. Unchanged stamps mean the operator has put nothing in since the
    /// line, and nothing waits. Changed stamps, or a line this c11 has no record of writing, wait out
    /// `MailboxDoorbell.quietWindow` from the newest stamp, whether or not the panel is focused: text typed just
    /// before the operator clicked away is as undrawn as text typed in a focused panel.
    static func operatorSettle(atLine: MailboxDoorbell.Ledger.LineStamps?, keyAt: Date?, inputAt: Date?,
                               now: Date) -> TimeInterval? {
        if let atLine, atLine.keyAt == keyAt, atLine.inputAt == inputAt { return nil }
        guard let age = operatorKeyAge(keyAt: keyAt, inputAt: inputAt, now: now) else { return nil }
        guard age < MailboxDoorbell.quietWindow else { return nil }
        return age >= 0 ? MailboxDoorbell.quietWindow - age : MailboxDoorbell.quietWindow
    }

    /// C11-748: the ledger after a ring the operator's input cut short (they typed or clicked in the panel
    /// before its end was known). `strandedEpoch` is set for the Return of a line already in the composer.
    /// A Return that was written counts as pressed: toward the limit for such a line, and as a line that may
    /// still be there for a fresh ring. True when the line is to be looked at again.
    static func cutShortByOperator(ledger: inout MailboxDoorbell.Ledger, strandedEpoch: String?,
                                   returnWritten: Bool, at now: Date) -> Bool {
        if returnWritten {
            if let strandedEpoch {
                ledger.recordStrandedReturnNotTaken(at: now, epoch: strandedEpoch)
            } else {
                ledger.strandedPending = true
            }
        }
        return strandedEpoch != nil || ledger.withheldLine || ledger.strandedPending
    }

    /// C11-748: the ledger after one read of the composer. A read without the line ends the stranded belief; a
    /// headless read that does so ends that hold too. The count of untaken Returns is not a belief about the
    /// screen and no read changes it.
    static func recordRead(pending: Bool, clearsHeadless: Bool, in ledger: inout MailboxDoorbell.Ledger) {
        ledger.strandedPending = pending
        if clearsHeadless { ledger.headlessStrandedEpoch = nil }
    }

    /// Whether the line may still be in the composer after this read.
    /// An unread or unreadable prompt keeps the current belief.
    static func strandedPendingAfterRead(
        current: Bool,
        prompt: PromptInputState?,
        composer: FeedAnswerComposerCheck?
    ) -> Bool {
        switch prompt {
        case .draft:
            return composer == .matches || composer == .notVisible
        case .empty, .suggestion:
            return false
        case .dialog, .unknown, .unavailable, nil:
            return current
        }
    }

    /// C11-710, C11-713: the mark on c11's own line once a ring has ended. `before` is the mark as it stood when
    /// the ring started. A fresh ring writes its line and its Return as two writes: `line` is the first, `submit`
    /// the second (nil when it was never asked for). A line that went out, whole or in part, sets the mark. A
    /// Return that was written ends it: the check read the composer empty before the line, so no older line is
    /// left, and this line has its Return. A ring that wrote nothing, and a Return pressed on a stranded line,
    /// leave it.
    static func withheldLineAfterRing(before: Bool, freshRing: Bool, line: HCInputOutcome?,
                                      submit: HCInputOutcome?) -> Bool {
        guard freshRing else { return before }
        if case .written(let receipt)? = submit, receipt.returnWritten { return false }
        switch line {
        case .written(let receipt)?, .uncertain(let receipt)?: return receipt.bodyBytesWritten > 0 ? true : before
        case .refused?, nil: return before
        }
    }

    /// The quiet window uses the newer of a terminal key and text-box input.
    /// Nil when the operator has not touched the panel.
    static func operatorKeyAge(keyAt: Date?, inputAt: Date?, now: Date) -> TimeInterval? {
        let newest = [keyAt, inputAt].compactMap { $0 }.max()
        return newest.map { now.timeIntervalSince($0) }
    }

    /// Unsent text-box text. Whitespace does not count: a submit of it would
    /// not splice a message onto the doorbell line.
    static func textBoxHoldsUnsent(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// C11-712: whether a screen shows an agent idle at its prompt, for a panel whose turn state c11 does not know.
///
/// The composer read alone cannot say: Claude Code and Codex keep an empty composer on screen while they work,
/// and take a typed line as a message for the running turn. The rows around the composer do say: a working
/// agent draws its spinner row above the composer and `esc to interrupt` beside it. The waiting check already
/// reads those rows (`WaitingCheckScreen.isBusy`); this is the same judgement on the rows the composer read took.
///
/// Only an agent whose working screen c11 knows can be shown idle. Any other is `unread`, and holds.
enum MailboxIdleScreen {
    enum Verdict: String, Equatable, Sendable {
        /// The rows around the composer show no live turn.
        case idle
        /// A spinner row or `esc to interrupt` is on screen.
        case liveTurn = "live_turn"
        /// The rows could not be read whole, or c11 does not know this agent's working screen.
        case unread
    }

    /// The hold a panel's mail waits under while its turn is unknown and its screen does not show it idle.
    static let hold = "turn_unknown"
    /// The agents whose working rows `WaitingCheckScreen.isBusy` reads. dsh is left out on purpose: its
    /// console draws no row for a running turn, so its screen can never show it idle. Its plugin reports
    /// every turn edge instead.
    static let harnesses: Set<String> = ["claude-code", "codex"]
    /// How long a turn-unknown hold lasts before the panel says so. A doorbell that waits for a turn end
    /// waits as long as the turn does, and most turns end inside ten minutes; this is the held series' own
    /// bound (`MailboxDoorbellSequence.draftRecheckBound`), after which the mail is looked at once a minute.
    /// Past it the hold is no longer a moment's wait, so the panel shows a line. Nothing is typed.
    static let ceiling: TimeInterval = MailboxDoorbellSequence.draftRecheckBound

    static func knows(harness: String?) -> Bool {
        guard let harness else { return false }
        return harnesses.contains(harness.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// `lines` are the screen rows the composer read took, top to bottom. `complete` is false when the read was
    /// clipped.
    static func verdict(lines: [String]?, complete: Bool, harness: String?) -> Verdict {
        guard knows(harness: harness), complete, let lines, !lines.isEmpty else { return .unread }
        return showsLiveTurn(lines) ? .liveTurn : .idle
    }

    /// A working row cut short by a narrow panel: a status glyph, words, then an elapsed time in a bracket
    /// that never closes (`• Working (2h 18m • esc to…`). The whole row carries `esc to interrupt`, which
    /// `WaitingCheckScreen.isBusy` reads; this catches the row whose end fell off the screen.
    private static let clippedWorkingRow = try! NSRegularExpression(
        pattern: #"^\s*[•◦✻✽✶✳✢·*]\s+\S[^()]*\(\d+\s?[hms][^)]*$"#, options: [])

    static func showsLiveTurn(_ lines: [String]) -> Bool {
        if WaitingCheckScreen.isBusy(lines: lines) { return true }
        return lines.contains { line in
            clippedWorkingRow.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
        }
    }

    /// The verdict for one composer read: its cursor rows, then its bottom rows when it read them (a Claude
    /// Code panel always does). Either window showing a live turn is a live turn.
    static func verdict(region: PromptRegionSnapshot, harness: String?) -> Verdict {
        guard knows(harness: harness) else { return .unread }
        // A clipped cursor window is judged from the bottom rows alone, as the composer is.
        var windows: [(rows: [PromptRegionRow], cells: [PromptRegionCell], text: Data)] = []
        if region.complete { windows.append((region.rows, region.cells, region.text)) }
        if let bottom = region.screenBottom, bottom.complete { windows.append((bottom.rows, bottom.cells, bottom.text)) }
        guard !windows.isEmpty else { return .unread }
        var sawRows = false
        for window in windows {
            guard let lines = rowTexts(rows: window.rows, cells: window.cells, text: window.text) else { return .unread }
            if lines.isEmpty { continue }
            sawRows = true
            if showsLiveTurn(lines) { return .liveTurn }
        }
        return sawRows ? .idle : .unread
    }

    /// How many rows up from the foot of the screen the second read looks.
    static let tallFoot = 40

    /// The verdict once the rows around the composer read as idle (`near`), from the foot of the whole screen
    /// (`screen`, top to bottom; nil when it could not be read). A long task list can sit between an agent's
    /// working row and its composer, out of the composer read's rows, and a narrow panel cuts `esc to
    /// interrupt` off the last row. `WaitingCheckScreen.isBusy` reads a 20-row foot, so the 20 rows above it
    /// are asked too.
    static func verdict(near: Verdict, screen: [String]?) -> Verdict {
        guard near == .idle else { return near }
        guard var screen else { return .unread }
        while let last = screen.last, last.allSatisfy(\.isWhitespace) { screen.removeLast() }
        let foot = Array(screen.suffix(tallFoot))
        if showsLiveTurn(Array(foot.suffix(tallFoot / 2))) { return .liveTurn }
        // Higher up is mostly what the agent last said, where words such as `esc to interrupt` can be quoted.
        // Only a working row itself counts there.
        let upper = foot.dropLast(tallFoot / 2)
        return upper.contains { workingRow.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
            ? .liveTurn : .idle
    }

    /// An agent's working row, whole: a spinner glyph, one word ending in an ellipsis, then its bracket
    /// (`✢ Beboppin'… (9m 20s · ↓ 33.4k tokens)`).
    private static let workingRow = try! NSRegularExpression(pattern: #"^\s*[✻✽✶✳✢·*]\s+\S+…\s*\("#, options: [])

    /// Each row's text. Nil when a row or cell points outside the capture.
    static func rowTexts(rows: [PromptRegionRow], cells: [PromptRegionCell], text: Data) -> [String]? {
        let bytes = [UInt8](text)
        var lines: [String] = []
        lines.reserveCapacity(rows.count)
        for row in rows {
            guard row.cellRange.lowerBound >= 0, row.cellRange.upperBound <= cells.count else { return nil }
            var line = ""
            for cell in cells[row.cellRange] {
                guard cell.textOffset >= 0, cell.textLength >= 0, cell.textOffset <= bytes.count,
                      cell.textLength <= bytes.count - cell.textOffset else { return nil }
                guard cell.textLength > 0 else { continue }
                line += String(decoding: bytes[cell.textOffset..<(cell.textOffset + cell.textLength)], as: UTF8.self)
            }
            lines.append(line)
        }
        return lines
    }

    /// When a panel's turn-unknown hold began, and the mail it began for.
    struct HoldClock: Equatable {
        var began: Date
        var ids: Set<String>
    }

    /// What one row written for a panel's waiting mail says about that hold.
    enum HoldRow: Equatable {
        /// Held again as turn-unknown.
        case held
        /// A ring was taken, or the turn is known again: the hold is over.
        case ended
        /// Anything else (a ring that started and was then refused, a busy read, the operator typing). The
        /// hold may resume at the next look, so its clock keeps running.
        case other
    }

    /// What a row means for the hold. `ring`: the row is a ring's own (it started, or its Return was taken).
    /// A row that names the hold keeps it, whatever kind of row it is; a taken ring or a turn c11 knows again
    /// (`gate_closed`) ends it. `hold` is the hold the clock is for.
    static func holdRow(ring: Bool, reason: String, hold: String = MailboxIdleScreen.hold) -> HoldRow {
        if ring { return reason == "started" ? .other : .ended }
        if reason == hold { return .held }
        return reason == "gate_closed" ? .ended : .other
    }

    /// The hold's clock after one more row. A hold that flickers through other rows keeps the time it began,
    /// so the panel's line still comes up at the ceiling. A hold for mail that has all gone starts afresh.
    static func holdClock(_ clock: HoldClock?, row: HoldRow, queuedIds: [String], now: Date) -> HoldClock? {
        switch row {
        case .ended: return nil
        case .other: return clock
        case .held:
            let queued = Set(queuedIds)
            if let clock {
                let still = clock.ids.intersection(queued)
                if !still.isEmpty { return HoldClock(began: clock.began, ids: still) }
            }
            return HoldClock(began: now, ids: queued)
        }
    }

    /// Whether a turn-unknown hold that began at `since` has outlasted the ceiling.
    static func pastCeiling(since: Date?, now: Date) -> Bool {
        guard let since else { return false }
        return now.timeIntervalSince(since) >= ceiling
    }

    /// Whether the panel says so for a hold that began at `since`. An agent whose idle screen c11 can read is
    /// rung the moment that screen shows it idle, so its hold is a wait until it has outlasted the ceiling. An
    /// agent c11 has no reader for (Grok, OpenCode, Pi) cannot be rung this way at all: only a turn report
    /// ends its hold, so the panel says so from the hold's first look.
    static func showsOnPanel(since: Date?, now: Date, harness: String?) -> Bool {
        guard let since else { return false }
        return !knows(harness: harness) || pastCeiling(since: since, now: now)
    }

    /// The count the panel shows for a hold that began at `since`: the mail no ring has covered, once the
    /// panel says so (`showsOnPanel`). Zero before that.
    static func panelCount(since: Date?, now: Date, harness: String?, queuedIds: [String], coveredIds: Set<String>) -> Int {
        guard showsOnPanel(since: since, now: now, harness: harness) else { return 0 }
        return MailboxHoldNotice.uncoveredCount(queuedIds: queuedIds, coveredIds: coveredIds)
    }
}

/// C11H-304, C11H-306: the names mail to a panel with no screen is held under, on the held-composer series.
enum MailboxHeadlessHold {
    /// Nothing shows the agent idle: neither hc, nor its own turn reports, nor its screen (C11-790), or its core
    /// cannot be reached.
    static let notIdle = "headless_status"
    /// The agent may be at its prompt, but its composer could not be read (hc unreachable, a screen still being
    /// drawn, a composer shape the classifier does not know). The row carries the read's why.
    static let unread = "composer_unread"
}

/// C11H-304, C11H-306: the prompt read for a terminal with no screen, such as a hidden workspace's panel restored
/// headless after a relaunch, or one launched in a workspace nobody views. hc's own record of the agent's status
/// (OSC 7501) says whether it is at its prompt: blocked is a dialog. hc can keep `working` long after a turn ended,
/// or never hear a status, so any other word is settled by what rings a panel with a screen (`Standing`, C11-790):
/// the agent's own turn reports, then its screen. At its prompt, the composer is
/// read from hc's paint of the screen (`HCComposerObservation`) and classified exactly as the screen path classifies
/// its own capture: an empty composer or a dim suggestion rings, typed text holds as a draft, a dialog holds.
enum MailboxHeadlessPrompt {

    struct Read: Equatable {
        var prompt: PromptInputState?
        var hold: String?
        /// Why the composer read failed.
        var why: String? = nil
        /// A draft's typed text, for the stranded look. Transient.
        var composer: String? = nil
    }

    /// C11-790: where the agent stands, from hc's word and the turn gate a panel with a screen is rung on.
    enum Standing: Equatable {
        /// hc reports it idle or done.
        case hcIdle
        /// hc does not, but the agent's own last turn report (a hook, a plugin, a transcript) is its turn's end.
        case turnEnded
        /// Nothing reports its turn. Only its screen can say.
        case unknown
        /// hc reports it on a question or dialog.
        case blocked
        /// Mid-turn, or its terminal cannot be reached.
        case notReady

        /// Whether a ring may go on to read the composer.
        var mayRing: Bool { self == .hcIdle || self == .turnEnded || self == .unknown }
    }

    /// `reachable`: hc's record is of a running terminal on a core c11 can reach.
    static func standing(reachable: Bool, hc: HCAgentReadiness, gate: MailboxStdinBuffer.PromptGate) -> Standing {
        guard reachable else { return .notReady }
        switch hc {
        case .ready: return .hcIdle
        case .blocked: return .blocked
        case .waiting:
            switch gate {
            case .open: return .turnEnded
            case .unknown: return .unknown
            case .closed: return .notReady
            }
        }
    }

    /// How long a working row on screen outranks the agent's own report that its turn ended. Past it (at the look
    /// 50 s in) the report stands, as it does at once for a panel with a screen: words like `Thinking…` can be the
    /// agent's own text.
    static let turnEndedBound: TimeInterval = 45

    /// Since when a panel's paint has read the same. Uptime, so a sleeping Mac's frozen screen does not count.
    struct StillScreen: Equatable {
        let frame: Int
        let since: UInt64

        /// After one more read. A failed read ends it.
        static func next(_ prior: StillScreen?, frame: Int?, now: UInt64) -> StillScreen? {
            guard let frame else { return nil }
            return prior?.frame == frame ? prior : StillScreen(frame: frame, since: now)
        }

        func age(now: UInt64) -> TimeInterval { Double(now &- since) / 1_000_000_000 }
    }

    /// Whether the screen lets the line, or its Return, be typed. `heldFor`: how long this mail has been held as
    /// `notIdle`. `stillFor`: how long the screen has not changed. An agent c11 has no idle screen for (Grok,
    /// OpenCode, Pi, dsh) that reports nothing is rung once its screen has stood still for the turn-unknown
    /// ceiling: a working one keeps drawing. A working row holds an agent whose turn is unknown while it shows.
    static func screenAdmits(_ standing: Standing, idleScreen: MailboxIdleScreen.Verdict, heldFor: TimeInterval,
                             stillFor: TimeInterval) -> Bool {
        switch standing {
        case .hcIdle: return true
        case .turnEnded: return idleScreen != .liveTurn || heldFor >= turnEndedBound
        case .unknown: return idleScreen == .idle || (idleScreen == .unread && stillFor >= MailboxIdleScreen.ceiling)
        case .blocked, .notReady: return false
        }
    }

    /// Nil when the agent may be at its prompt and its composer has not been read yet: the caller reads it first.
    static func read(standing: Standing, composer: HCComposerObservation?, heldFor: TimeInterval = 0,
                     stillFor: TimeInterval = 0) -> Read? {
        switch standing {
        case .blocked: return Read(prompt: .dialog)
        case .notReady: return Read(prompt: nil, hold: MailboxHeadlessHold.notIdle)
        case .hcIdle, .turnEnded, .unknown:
            guard let composer else { return nil }
            switch composer.state {
            case .empty, .suggestion:
                guard screenAdmits(standing, idleScreen: composer.idleScreen, heldFor: heldFor,
                                   stillFor: stillFor) else {
                    return Read(prompt: nil, hold: MailboxHeadlessHold.notIdle)
                }
                return Read(prompt: composer.state)
            case .draft, .dialog:
                return Read(prompt: composer.state, composer: composer.composer)
            case .unknown, .unavailable:
                return Read(prompt: nil, hold: MailboxHeadlessHold.unread, why: composer.why)
            }
        }
    }

    /// Before the doorbell's text: a fresh read shows an empty composer or a dim suggestion, as the screen path's
    /// guard requires.
    static func admitsText(_ composer: HCComposerObservation) -> Bool {
        FeedAnswerPromptCommit.admits(composer.state)
    }

    /// The hold a refused ring's read before its text explains: a draft or a dialog it saw, or a composer it could
    /// not read, or a screen that did not show the agent idle (`idleRefused`). Nil when the read admitted the text and
    /// something else refused it.
    static func heldReason(afterRefusedRead read: HCComposerObservation?, idleRefused: Bool = false)
        -> (reason: String, why: String?)? {
        if idleRefused { return (MailboxHeadlessHold.notIdle, nil) }
        switch read?.state {
        case .draft?: return ("draft", nil)
        case .dialog?: return ("dialog", nil)
        case .unknown?, .unavailable?: return (MailboxHeadlessHold.unread, read?.why)
        case .empty?, .suggestion?, nil: return nil
        }
    }

    /// How many reads before the Return wait for the agent to echo the line, and the gap between them.
    static let returnReadAttempts = 4
    static let returnReadGapNanoseconds: UInt64 = 250_000_000

    /// Before its Return: a fresh read shows exactly the doorbell line in the composer, the screen path's rule.
    static func admitsReturn(_ composer: HCComposerObservation) -> Bool {
        MailboxDoorbellSequence.preReturn(rowIsCurrent: true, operatorInputUnchanged: true, agentOwnsTerminal: true,
            captured: true, prompt: composer.state, composer: composer.composer, journalTurnOpen: false,
            journalInterruptionSettling: false) == nil
    }

    /// What one headless ring's Return came to. Mail is delivered only on the agent's own evidence of a turn;
    /// a Return that was not taken, or a line typed with its Return cut, is held as stranded with why.
    enum Result: Equatable {
        case delivered
        case stranded(why: String)
        case failed(reason: String)
    }

    /// The line's write, whether a read then showed exactly the line, and the Return's own write (nil when it was
    /// not sent). Text with no Return after it may be sitting in the composer: stranded, never typed again.
    static func result(text: HCInputOutcome, lineRead: Bool, returnOutcome: HCInputOutcome?,
                       verdict: SendSubmitConfirmation.Verdict?) -> Result {
        switch text {
        case .refused(let reason):
            return .failed(reason: "hc_input_" + reason.rawValue)
        case .uncertain(let receipt):
            return receipt.bodyBytesWritten > 0 ? .stranded(why: "return_cut") : .failed(reason: "hc_input_uncertain")
        case .written(let receipt):
            guard receipt.bodyBytesWritten > 0 else { return .failed(reason: "hc_input_uncertain") }
        }
        guard lineRead, case .written(let receipt)? = returnOutcome, receipt.returnWritten else {
            return .stranded(why: "return_cut")
        }
        switch verdict {
        case .confirmed?: return .delivered
        case .unconfirmed(let why)?: return .stranded(why: why)
        case .pending?, nil: return .stranded(why: "no_turn_start")
        }
    }

    /// The pause between the line and its Return: the encoder's own settle delay for mailbox input. Tests shorten it.
    nonisolated(unsafe) static var returnSettleOverrideNanoseconds: UInt64?
    static func returnSettleNanoseconds() -> UInt64 {
        returnSettleOverrideNanoseconds ?? HCHeadlessInputEncoder.settleDelayNanoseconds(.mailbox)
    }
}

/// C11-713: the ring of a panel with a screen, as the writes it makes. The line and its Return are two
/// writes with the check between them, as the ring of a panel with no screen writes them. Each write is
/// checked before any byte and refused whole, and nothing is asked between a write's text and its Return, so
/// a check that says no costs the Return and nothing else: no write is cut, and the panel's input is not
/// paused.
enum MailboxDoorbellRing {
    struct Write: Equatable, Sendable {
        let text: String
        /// Whether a Return follows the text in this same write.
        let submit: Bool
    }

    /// The line goes out with no Return of its own.
    static let line = Write(text: MailboxDoorbell.text, submit: false)
    /// The Return, alone, once a look has read exactly the line back.
    static let bareReturn = Write(text: "", submit: true)

    struct Effects {
        /// One write through the panel's input. The panel's check (`needsComposer`: the line must be in the
        /// composer) is asked once more before any byte, on the screen the input itself holds current.
        var write: @MainActor (Write, _ needsComposer: Bool) async -> HCInputOutcome
        /// One look at the panel, now: may the Return go in?
        var look: @MainActor () -> Bool
        /// Whether the look's no could come out differently a moment later (a busy read, a line not drawn yet).
        var lookAgain: @MainActor () -> Bool
        /// A test's forced no (`debug.mailbox.refuse_return_check`).
        var forcedRefusal: @MainActor () -> Bool = { false }
        /// The burst the agent must see end before a Return is a submit.
        var settle: @MainActor () async -> Void
        var sleep: @MainActor (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    }

    struct Result {
        /// The line's write. Nil for a look that found the line already there (a stranded line).
        var line: HCInputOutcome?
        /// The Return's write. Nil when it was never asked for.
        var submit: HCInputOutcome?
        /// A fresh ring whose line is in the composer and whose Return was not written.
        var returnWithheld = false
    }

    /// How long the Return waits for its turn at the panel's input. Another writer's input that is about to
    /// be refused can be ahead of it for a moment; without a wait the Return would be refused in its place.
    static let returnWaitSeconds: TimeInterval = 1.5

    /// C11-722: whether another writer's input has gone to the panel since c11 wrote its line, or is on its
    /// way. `countedBefore` is the panel's count of other writers' writes before the line (nil when c11 could
    /// not count: the panel is then not c11's to type into); `inFlight` and `waiting` are another writer's
    /// input at the panel's input port or queued for it. Asked from inside c11's own write (`duringOwnWrite`),
    /// which holds the port, only what has already gone out counts: what queues behind goes out after c11's
    /// bytes, and c11's own write is itself what is at the port.
    static func othersWrote(countedBefore: UInt64?, countedNow: UInt64, inFlight: Bool, waiting: Bool,
                            keyTransaction: Bool, duringOwnWrite: Bool) -> Bool {
        guard let countedBefore else { return true }
        if countedNow != countedBefore || keyTransaction { return true }
        return !duringOwnWrite && (inFlight || waiting)
    }

    /// Panels with a doorbell line out and unsettled: from before the line is written until its Return has
    /// been written or refused, or, when the Return was withheld, until the caller has finished with the line
    /// (`settled`). `c11 send` and `c11 send-key` report busy for such a panel: text sent in that gap would be
    /// joined to the line, or submitted by its Return, and a key would edit the line.
    @MainActor private static var open: Set<UUID> = []
    @MainActor static func isOpen(_ panelID: UUID) -> Bool { open.contains(panelID) }
    @MainActor static func settled(_ panelID: UUID) { open.remove(panelID) }

    @MainActor
    static func run(panelID: UUID, freshRing: Bool, _ effects: Effects) async -> Result {
        open.insert(panelID)
        let result = await sequence(freshRing: freshRing, effects)
        if !result.returnWithheld { open.remove(panelID) }
        return result
    }

    @MainActor
    private static func sequence(freshRing: Bool, _ effects: Effects) async -> Result {
        var result = Result()
        if freshRing { result.line = await effects.write(line, false) }
        var lineWritten = !freshRing
        if case .written(let receipt)? = result.line, receipt.bodyBytesWritten > 0 { lineWritten = true }
        guard lineWritten else { return result }
        var allowed = !freshRing
        if freshRing {
            await effects.settle()
            // C11-710: one look can lose the terminal's lock to a redraw, or land before the agent has drawn
            // the line. A no that another look cannot change is not asked again.
            for look in 0..<MailboxDoorbellRecovery.returnLooks {
                if look > 0 { await effects.sleep(MailboxDoorbellRecovery.returnLookGapNanoseconds) }
                if effects.forcedRefusal() { break }
                if effects.look() { allowed = true; break }
                guard effects.lookAgain() else { break }
            }
        }
        guard allowed else {
            result.returnWithheld = true
            return result
        }
        result.submit = await effects.write(bareReturn, true)
        // A repaint between the screen read and the byte refuses the write with nothing sent. That says
        // nothing about the prompt, so the Return is asked for once more.
        if case .refused(.screenUnavailable)? = result.submit { result.submit = await effects.write(bareReturn, true) }
        // Refused before any byte, by that check or by the panel's input: the line is there with no Return.
        if freshRing, case .refused? = result.submit { result.returnWithheld = true }
        return result
    }
}

/// C11-748: what one look read beside c11's own line, whole, in the composer: other writers' writes to the panel
/// so far (nil when c11 cannot count for it) and the operator's key and input stamps. The Return that look asks
/// for is written only while all three still stand.
struct MailboxStrandedLineLook: Equatable {
    var othersCount: UInt64?
    var operatorKeyAt: Date?
    var operatorInputAt: Date?
}

/// C11-710, C11-713: what c11 does when the check before its own doorbell's Return says no.
///
/// The doorbell writes its line and its Return as two writes, with that check between them. A no leaves the
/// line in the agent's composer, whole, with no Return; no write was cut, so the panel's input is not paused.
/// This undoes c11's own line, and nothing else:
///
/// - only the mailbox doorbell's own fresh ring. An agent's `send`, a Feed answer, a launch line, a resume and
///   the operator's keys are never undone;
/// - only while the screen shows exactly that line in the composer, the operator has touched nothing, and no
///   other writer's input has gone to the panel or is waiting to (C11-722). Other text, a dialog, a line that
///   is gone or a screen that cannot be read: nothing is typed;
/// - nothing here presses Return. The line is cleared, the mail stays unread, and it rings again at the
///   agent's next idle period;
/// - at most `limit` times in a row. After that the line is left where it is.
///
/// C11-748: the clear is for a check that said a definite no (the agent began a turn, a dialog, other text).
/// A check that only ran out of looks before the line showed (`waitsForLine`) clears nothing: there is nothing
/// to read yet and the Return is still owed. Either way a line still in the composer is c11's own stranded
/// line: the looks that follow read it, and one that reads exactly the line at an idle prompt presses Return
/// on it (`MailboxDoorbellSequence.submitsStranded`), at most `returnLimit` times in a row.
enum MailboxDoorbellRecovery {
    /// The hold a paused panel's mail waits under.
    static let pausedHold = "input_paused"
    /// C11-748: Returns in a row on a line already in the composer that the agent does not take, before c11
    /// stops pressing.
    static let returnLimit = 3
    /// C11-748: the hold once c11 has stopped acting on its own line: `returnLimit` Returns went untaken, or a
    /// clear key could not be confirmed. The composer still reads as the line; c11 presses nothing more and
    /// says so by this name.
    static let unrecoveredHold = "stranded_unrecovered"
    /// C11-748: how long after a ring the looks keep waiting for a line the agent has not drawn.
    static let lineWait: TimeInterval = 60
    /// The check's reasons that say only "not seen yet": a read that lost the terminal's lock, a screen that
    /// could not be judged, a line the agent has not drawn.
    static let unseenChecks: Set<String> = ["read_busy", "screen_unread", "line_not_shown"]

    /// C11-748: whether a withheld Return waits for its line instead of clearing it. True when c11's own check
    /// was what withheld it (`cause`), and its last look saw nothing wrong, only no line yet.
    static func waitsForLine(cause: String, check: String?) -> Bool {
        guard cause == "prompt_changed", let check else { return false }
        return unseenChecks.contains(check)
    }
    /// The re-look row written when c11 has cleared its own line.
    static let clearedRelook = "line_cleared"
    /// How many times the doorbell's check looks before it withholds the Return, and the gap between looks.
    static let returnLooks = HCInputRequest.returnGuardLooksLimit
    static let returnLookGapNanoseconds = HCInputRequest.returnGuardLookGapNanoseconds
    /// Clears in a row, with no submitted ring between them, before a withheld line is left in place.
    static let limit = 3
    /// Reads of the composer in one step, and the gap between them.
    static let looks = 3
    static let lookGapNanoseconds: UInt64 = 75_000_000
    /// Reads after the clear key, while the agent redraws its composer.
    static let confirmLooks = 8
    /// The key that clears the line, as `c11 send-key` names it, and the composers it is proven to clear.
    static let clearKey = "ctrl+u"
    static let harnesses: Set<String> = ["codex", "claude-code", "dsh"]

    /// What the composer held at one look.
    enum Composer: Equatable {
        /// Exactly the doorbell line, and nothing else.
        case line
        case empty
        /// Typed text that is not the line.
        case other
        case dialog
        /// The screen could not be read, or its composer could not be judged.
        case unread
    }

    static func composer(state: PromptInputState?, text: String?) -> Composer {
        guard let state else { return .unread }
        switch state {
        case .draft:
            return FeedAnswerComposerCheck.compare(state: .draft, composer: text, expected: MailboxDoorbell.text) == .matches
                ? .line : .other
        case .empty, .suggestion: return .empty
        case .dialog: return .dialog
        case .unknown, .unavailable: return .unread
        }
    }

    /// C11-751: what a look acts on once the journal has been asked. With a dialog open by the journal's word
    /// (`MailboxStdinDelivery.journalAskOpen`) no key goes in, whatever the composer reads as: a clear key
    /// pressed then lands with the dialog on screen.
    static func composer(_ read: Composer, askOpen: Bool) -> Composer {
        askOpen ? .dialog : read
    }

    /// One look at the panel: the composer, and the facts that must hold beside it.
    struct Look: Equatable {
        /// The same panel and terminal the doorbell rang.
        var sameTarget = true
        var agentOwnsTerminal = true
        /// No key, click or text-box input since before the ring, and no unsent text in the text box.
        var operatorUntouched = true
        var composer: Composer
    }

    /// Why a recovery stopped. The raw value is the word in the log.
    enum Stop: String, Equatable {
        case harness = "harness"
        case limit = "recovery_limit"
        case targetChanged = "target_changed"
        case operatorInput = "operator_input"
        case notForeground = "not_foreground"
        case lineChanged = "line_changed"
        case dialog = "dialog"
        case lineGone = "line_gone"
        case screenUnread = "screen_unread"
        /// C11-722: another writer's input went to the panel, or is on its way, before the clear key.
        case otherWriter = "other_writer"
        case clearRefused = "clear_refused"
        case clearUnconfirmed = "clear_unconfirmed"
    }

    enum Outcome: Equatable {
        /// The line is cleared and two looks read the composer empty. The mail is still unread.
        case recovered
        /// The clear key went out and someone else's input followed it: text that is not c11's line appeared,
        /// or another writer's send was written, is being written or is waiting for the port. c11 types
        /// nothing more, and no look presses Return on whatever is left of the line (`Ledger.clearUnconfirmed`).
        case overtaken
        /// The line was left as it is: nothing was typed, or the clear key went out and the line is still
        /// there or cannot be read (`clearUnconfirmed`). With nothing typed it is c11's stranded line, read by
        /// the looks that follow; after an unconfirmed key no look presses Return on it.
        case kept(Stop)
    }

    /// Nil when c11 may undo this line: a composer whose clear key is proven, and under the limit.
    static func refusal(harness: String?, recoveries: Int) -> Stop? {
        guard let harness, harnesses.contains(harness.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
            return .harness
        }
        guard recoveries < limit else { return .limit }
        return nil
    }

    /// Nil when this look permits acting on the line.
    static func stop(for look: Look) -> Stop? {
        guard look.sameTarget else { return .targetChanged }
        guard look.operatorUntouched else { return .operatorInput }
        guard look.agentOwnsTerminal else { return .notForeground }
        switch look.composer {
        case .line: return nil
        case .empty: return .lineGone
        case .other: return .lineChanged
        case .dialog: return .dialog
        case .unread: return .screenUnread
        }
    }

    /// A look that may be different a moment later: a busy read, or a line still landing.
    static func looksAgain(after stop: Stop) -> Bool {
        stop == .screenUnread || stop == .lineGone
    }

    /// The effects one recovery needs, so the sequence runs without a window.
    struct Effects {
        /// One read of the panel, now.
        var look: @MainActor () -> Look
        /// Presses the clear key. False when there is no terminal to press it in.
        var pressClear: @MainActor () -> Bool
        /// Whether another writer's input went to the panel, is going in, or is waiting to, since c11 wrote
        /// its line: a send or a Feed answer handed to the port, in flight or queued for it, or a key
        /// transaction under way. The operator's own input is in each look.
        var othersWrote: @MainActor () -> Bool
        var sleep: @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    }

    /// The ledger after one recovery. A recovery that pressed the clear key counts toward the limit whatever
    /// came next. Only a confirmed clear ends the stranded belief and the mark; a key nothing confirmed bars
    /// any later Return on that line (C11-748).
    static func record(_ outcome: Outcome, in ledger: inout MailboxDoorbell.Ledger) {
        switch outcome {
        case .recovered:
            ledger.strandedPending = false
            ledger.withheldLine = false
            ledger.strandedReturnsNotTaken = 0
            ledger.clearUnconfirmed = false
            ledger.withheldRecoveries += 1
        case .overtaken, .kept(.clearUnconfirmed):
            ledger.withheldRecoveries += 1
            // C11-748: the key went out and nothing confirmed it. The screen may still show a line the agent
            // has dropped, so no Return follows it.
            ledger.clearUnconfirmed = true
        case .kept:
            break
        }
    }

    /// One recovery. Nothing is paused when this starts and nothing here pauses, so stopping anywhere leaves
    /// the line in the composer, marked, and the mail held behind it.
    @MainActor
    static func run(_ effects: Effects) async -> Outcome {
        // The read, the operator's stamps, the other writers and the key are one main-actor step: nothing
        // suspends between a look that reads the line and the key that clears it.
        var pressed = false
        var late: Stop = .screenUnread
        for attempt in 0..<looks {
            if attempt > 0 { await effects.sleep(lookGapNanoseconds) }
            if let stopped = stop(for: effects.look()) {
                late = stopped
                if looksAgain(after: stopped) { continue }
                break
            }
            // C11-722: a send that reached the port, or is waiting for it, may not be on screen yet. The look
            // above cannot see it, and the key would clear it before its own Return.
            guard !effects.othersWrote() else { late = .otherWriter; break }
            guard effects.pressClear() else { late = .clearRefused; break }
            pressed = true
            break
        }
        guard pressed else { return .kept(late) }
        // The agent redraws its composer a moment after the key. An empty composer is the recovery. Text that
        // is not c11's line is someone typing after the clear. Otherwise a line still there, or a screen that
        // cannot be read, is not a clear c11 can vouch for: the line stays marked and holds the mail.
        // Two empty looks in a row, not one: a look can land while the agent is redrawing its composer.
        var last = Composer.unread
        var empties = 0
        for _ in 0..<confirmLooks {
            await effects.sleep(lookGapNanoseconds)
            last = effects.look().composer
            empties = last == .empty ? empties + 1 : 0
            if empties == 2 { return .recovered }
        }
        if last == .other || last == .dialog || effects.othersWrote() { return .overtaken }
        return .kept(.clearUnconfirmed)
    }
}

extension MailboxDoorbellRecovery {
    private static let logger = Logger(subsystem: "com.stage11.c11", category: "mailbox.doorbell")

    /// Notice level, so it is kept: the coordinator's own line says only that the prompt changed. `check` is the
    /// reason the doorbell's last look gave (`read_busy`, `line_not_shown`, `composer_changed`, `dialog`,
    /// `turn_open`, `not_foreground`, `operator_input`, `target_changed`).
    static func logWithheld(panelID: UUID, cause: String?, check: String?) {
        logger.notice("doorbell return withheld panel=\(panelID.uuidString, privacy: .public) cause=\(cause ?? "-", privacy: .public) check=\(check ?? "-", privacy: .public)")
    }

    /// C11-748: the check never saw the line, so nothing is cleared and the looks that follow wait for it.
    static func logAwaited(panelID: UUID) {
        logger.notice("doorbell line recovery panel=\(panelID.uuidString, privacy: .public) outcome=awaited")
    }

    static func logOutcome(panelID: UUID, _ outcome: Outcome) {
        let text: String
        switch outcome {
        case .recovered: text = "outcome=recovered"
        case .overtaken: text = "outcome=overtaken"
        case .kept(let stop): text = "outcome=kept why=\(stop.rawValue)"
        }
        logger.notice("doorbell line recovery panel=\(panelID.uuidString, privacy: .public) \(text, privacy: .public)")
    }
}

/// C11-710: why the doorbell's check last said no, written and read on the main actor.
@MainActor
final class MailboxDoorbellCheckNote {
    var why: String?

    /// Whether another look could answer differently: a read that lost the terminal's lock, a screen that could
    /// not be judged, or a line the agent has not drawn yet. The operator's input, a changed composer, a dialog,
    /// an open turn or a changed target stay what they are, and are not asked twice.
    var worthAnotherLook: Bool {
        why.map(MailboxDoorbellRecovery.unseenChecks.contains) ?? false
    }
}

#if DEBUG
/// C11-710, Debug builds only: makes the next doorbell's check before its Return answer no for one panel, so a
/// guest can show the recovery without waiting for a busy read. One shot, armed over the debug socket.
final class MailboxDoorbellDebugRefusal: @unchecked Sendable {
    static let shared = MailboxDoorbellDebugRefusal()

    private let lock = NSLock()
    private var armed: UUID?
    private var refusing: UUID?
    private var check = MailboxDoorbellDebugRefusal.plainCheck

    /// The reason a forced no gives unless the arming names another.
    static let plainCheck = "debug_refusal"

    /// A new arming replaces one no ring consumed, so an arming whose ring never came cannot stick.
    /// C11-748: `unseen` makes the forced no read as a line the check never saw (`line_not_shown`), the no
    /// that waits for the line instead of clearing it.
    func arm(panelID: UUID, unseen: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        armed = panelID
        check = unseen ? "line_not_shown" : Self.plainCheck
    }

    /// The reason the forced no gives for the ring that consumed the arming.
    var reason: String {
        lock.lock(); defer { lock.unlock() }
        return check
    }

    /// True for every look of the one ring that consumes the arming.
    func refuses(panelID: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if armed == panelID { armed = nil; refusing = panelID }
        return refusing == panelID
    }

    /// The ring that consumed the arming ended.
    func ringEnded(panelID: UUID) {
        lock.lock(); defer { lock.unlock() }
        if refusing == panelID { refusing = nil }
    }
}
#endif
