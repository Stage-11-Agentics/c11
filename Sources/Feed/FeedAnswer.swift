import Foundation

struct FeedAnswerProjectionRow: Equatable {
    let row: FeedRow
    let owner: JournalOwner?
    let sequence: Int64?
    let askEventID: UUID?
}

enum FeedAnswerStartKind: Equatable {
    case flag
    case turnEnd
}

/// Identity of the feed row a reply was submitted for. The journal sequence
/// prevents a delayed Return from answering a later ask in the same tab.
struct FeedAnswerIdentity: Equatable {
    let workspaceID: UUID
    let panelID: UUID
    let owner: JournalOwner
    let sequence: Int64
    let askEventID: UUID?
    let startKind: FeedAnswerStartKind
    let flagEpoch: Date?
}

enum FeedAnswerEligibility {
    static func capture(
        workspaceID: UUID,
        panelID: UUID,
        targetWorkspaceID: UUID?,
        owner: JournalOwner?,
        snapshot: JournalSnapshot?,
        attention: PanelAttentionSnapshot,
        projectedRow: FeedAnswerProjectionRow?
    ) -> FeedAnswerIdentity? {
        guard targetWorkspaceID == workspaceID,
              let owner,
              let snapshot,
              let projectedRow,
              owner == snapshot.owner,
              owner.panelID == panelID,
              snapshot.workspaceID == workspaceID,
              projectedRow.row.workspaceID == workspaceID,
              projectedRow.row.panelID == panelID,
              projectedRow.owner == owner,
              projectedRow.sequence == snapshot.lastSequence,
              attention.isFlagged ? projectedRow.row.flag != nil : projectedRow.row.kind == .turnEnd,
              FeedProjector.blockingKind(snapshot) == nil,
              attention.workspaceId == workspaceID,
              attention.surfaceId == panelID else { return nil }

        if attention.isFlagged {
            guard let epoch = attention.flagRaisedAt else { return nil }
            return FeedAnswerIdentity(
                workspaceID: workspaceID,
                panelID: panelID,
                owner: owner,
                sequence: snapshot.lastSequence,
                askEventID: projectedRow.askEventID,
                startKind: .flag,
                flagEpoch: epoch
            )
        }
        guard FeedProjector.isTurnEnd(snapshot) else { return nil }
        return FeedAnswerIdentity(
            workspaceID: workspaceID,
            panelID: panelID,
            owner: owner,
            sequence: snapshot.lastSequence,
            askEventID: projectedRow.askEventID,
            startKind: .turnEnd,
            flagEpoch: nil
        )
    }

    /// Rechecks the exact row before the delayed Return. A replaced flag epoch
    /// remains an eligible target, but it cannot be lowered by this reply.
    static func stillEligible(
        _ identity: FeedAnswerIdentity,
        targetWorkspaceID: UUID?,
        owner: JournalOwner?,
        snapshot: JournalSnapshot?,
        attention: PanelAttentionSnapshot
    ) -> Bool {
        guard targetWorkspaceID == identity.workspaceID,
              owner == identity.owner,
              let snapshot,
              snapshot.owner == identity.owner,
              snapshot.workspaceID == identity.workspaceID,
              snapshot.lastSequence == identity.sequence,
              FeedProjector.blockingKind(snapshot) == nil,
              attention.workspaceId == identity.workspaceID,
              attention.surfaceId == identity.panelID else { return false }

        switch identity.startKind {
        case .flag:
            return attention.isFlagged && attention.flagRaisedAt != nil
        case .turnEnd:
            return FeedProjector.isTurnEnd(snapshot)
        }
    }
}

/// C11-798: the question an answer link was drawn for, checked before the paste
/// and again before the Return. `feed.answer` carries none and takes any.
struct FeedAnswerExpectation: Equatable {
    /// A feed row's `ask_id`: this flag in these words, or this finished turn.
    var askID: String?
    /// The flag's raise time, which an edit to its reason keeps.
    var raisedAtMs: Int64?

    /// Read from the live flag and journal, never from the projection, which
    /// can be a moment behind. With neither field, only a finished turn fits:
    /// a flag raised since is another question.
    func accepts(attention: PanelAttentionSnapshot, turnEndedAtMs: Int64?) -> Bool {
        guard askID != nil || raisedAtMs != nil else { return !attention.isFlagged }
        if let raisedAtMs {
            // `raised_at` and `raised_at_ms` round differently, by a millisecond.
            guard attention.isFlagged, let raisedAt = attention.flagRaisedAt,
                  abs(raisedAt.timeIntervalSince1970 * 1000 - Double(raisedAtMs)) <= 1 else { return false }
        }
        guard let askID else { return true }
        if let reason = attention.flagReason {
            let raisedAt = attention.flagRaisedAt.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) }
            return askID == FeedAskID.flag(panelID: attention.surfaceId, raisedAtMs: raisedAt,
                                           kindID: attention.flagKind?.id, reason: reason)
        }
        return turnEndedAtMs.map { askID == FeedAskID.turn(panelID: attention.surfaceId, endedAtMs: $0) } ?? false
    }
}

enum FeedAnswerSubmitOutcome: Equatable {
    case targetLost
    case pastedNotSubmitted
    case submitUnconfirmed
    case submitted(flagLowered: Bool, flagEpoch: String?)
}

/// Empty-prompt admit shared by `c11 feed answer` and the mailbox doorbell.
/// A draft, a dialog, an unknown read, or an unreadable prompt does not admit.
enum FeedAnswerPromptCommit {
    static func admits(_ state: PromptInputState) -> Bool {
        if case .deliver(.checked) = SendInputGuard.decide(state: state, allowUnguarded: false) {
            return true
        }
        return false
    }

    static func refusalReason(_ state: PromptInputState) -> String {
        switch state {
        case .draft: return "draft"
        case .dialog: return "dialog"
        case .unknown: return "unknown_prompt"
        case .unavailable, .empty, .suggestion: return "unavailable"
        }
    }
}

enum FeedAnswerTextPolicy {
    /// One line, and no control character: a prompt never receives an escape
    /// sequence, whether it is spelled with ESC or as an 8-bit C1 control.
    static func refusalCode(for text: String) -> String? {
        if text.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) }) { return "multiline_unsupported" }
        if text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { return "not_prose" }
        return nil
    }
}

enum FeedAnswerTiming {
    // Give pasted text a bounded settle period before the exact composer and
    // target checks that guard the synthetic Return.
    static let additionalPasteSettleMilliseconds = 350

    static func returnDelayMilliseconds(baseDelayMs: Int, debugHoldMs: Int) -> Int {
        max(0, baseDelayMs) + additionalPasteSettleMilliseconds + max(0, debugHoldMs)
    }
}

/// A draft too wide for a one-row prompt, as c11's dsh plugin draws it:
/// `…<n>…<tail>`, where n is how many Unicode scalars are hidden before the
/// tail. A row too narrow even for that shows a bare `…` (`unreadable`).
///
/// Only the dsh reader makes one, and it puts `mark` in front. A terminal cell
/// never holds a NUL, so the same characters typed into another agent's
/// composer stay what they are: the operator's text.
struct ClippedDraft: Equatable {
    static let mark = "\0"
    static let unreadable = mark + "…"

    /// The dsh row's draft, marked when the plugin clipped it.
    static func marking(_ drawn: String) -> String {
        drawn == "…" || ClippedDraft(mark + drawn) != nil ? mark + drawn : drawn
    }

    let hidden: Int
    let tail: [Unicode.Scalar]

    var draftLength: Int { hidden + tail.count }

    init?(_ text: String) {
        guard text.unicodeScalars.first == "\0" else { return nil }
        let scalars = Array(text.unicodeScalars.dropFirst())
        guard scalars.first == "…", let close = scalars.dropFirst().firstIndex(of: "…"), close > 1,
              scalars[1..<close].allSatisfy({ ("0"..."9").contains($0) }),
              let hidden = Int(String(String.UnicodeScalarView(scalars[1..<close]))) else { return nil }
        self.hidden = hidden
        tail = Array(scalars[(close + 1)...])
    }

    /// `matches` when this is the clipped form of exactly `expected`,
    /// `notVisible` when it is the start of it (still landing).
    func compare(expected: String) -> FeedAnswerComposerCheck {
        let scalars = Array(expected.unicodeScalars)
        guard hidden <= scalars.count, draftLength <= scalars.count,
              scalars[hidden..<draftLength].elementsEqual(tail) else { return .changed }
        return draftLength == scalars.count ? .matches : .notVisible
    }
}

enum FeedAnswerComposerCheck: Equatable {
    case matches
    case notVisible
    case changed

    static func compare(state: PromptInputState, composer: String?, expected: String) -> Self {
        switch state {
        case .empty, .suggestion:
            return .notVisible
        case .draft:
            guard let composer else { return .changed }
            if composer == expected || unwrapped(composer) == expected { return .matches }
            if let clipped = ClippedDraft(composer) { return clipped.compare(expected: expected) }
            if composer == ClippedDraft.unreadable { return .notVisible }
            return expected.hasPrefix(composer) ? .notVisible : .changed
        case .dialog, .unknown, .unavailable:
            return .changed
        }
    }

    /// A TUI wraps a long composer onto the next row. That row is the same
    /// text, not an edit. Newlines and the indent on the continuation are
    /// presentation. Any other change stays a mismatch.
    private static func unwrapped(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// Last check before the delayed Return. This stays in the logic layer so the
/// close-during-paste race exercises the same fail-closed decision in tests
/// and in the terminal commit path.
enum FeedAnswerPreReturnCheck {
    static func outcome(
        targetIsCurrent: Bool,
        rowIsCurrent: Bool,
        operatorInputUnchanged: Bool,
        composer: FeedAnswerComposerCheck?
    ) -> FeedAnswerSubmitOutcome? {
        guard targetIsCurrent else { return .targetLost }
        guard rowIsCurrent, operatorInputUnchanged else { return .pastedNotSubmitted }
        guard let composer else { return nil }
        switch composer {
        case .matches: return nil
        case .notVisible: return .submitUnconfirmed
        case .changed: return .pastedNotSubmitted
        }
    }
}

struct FeedAnswerFailureDisposition: Equatable {
    let code: String
    let retry: String

    static func make(for outcome: FeedAnswerSubmitOutcome) -> Self? {
        switch outcome {
        case .targetLost: return Self(code: "target_lost", retry: "unsafe")
        case .pastedNotSubmitted: return Self(code: "pasted_not_submitted", retry: "unsafe")
        case .submitUnconfirmed: return Self(code: "submit_unconfirmed", retry: "unsafe")
        case .submitted: return nil
        }
    }
}

#if DEBUG
/// One-shot test control for holding a feed answer after paste, before its
/// Return callback is queued. It is absent from Release builds.
final class FeedAnswerDebugHold: @unchecked Sendable {
    static let shared = FeedAnswerDebugHold()

    private struct ArmedHold {
        let panelID: UUID
        let milliseconds: Int
    }

    private let lock = NSLock()
    private var armed: ArmedHold?

    @discardableResult
    func arm(panelID: UUID, milliseconds: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard armed == nil, (1...5_000).contains(milliseconds) else { return false }
        armed = ArmedHold(panelID: panelID, milliseconds: milliseconds)
        return true
    }

    func consume(panelID: UUID) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let armed, armed.panelID == panelID else { return nil }
        self.armed = nil
        return armed.milliseconds
    }

    func clear(panelID: UUID) {
        lock.lock()
        if armed?.panelID == panelID { armed = nil }
        lock.unlock()
    }
}
#endif

enum FeedAnswerFlagLowerOutcome {
    case lowered
    case replaced
    case unavailable
}

/// The caller supplies the result captured from `ghostty_surface_key`. A
/// failed/native-unconfirmed key path can never lower the flag or claim an answer.
enum FeedAnswerHandoff {
    static func outcome(
        nativeHandoff: Bool,
        startKind: FeedAnswerStartKind,
        lowerFlag: () -> FeedAnswerFlagLowerOutcome
    ) -> FeedAnswerSubmitOutcome {
        guard nativeHandoff else { return .submitUnconfirmed }
        guard startKind == .flag else { return .submitted(flagLowered: false, flagEpoch: nil) }
        switch lowerFlag() {
        case .lowered: return .submitted(flagLowered: true, flagEpoch: nil)
        case .replaced: return .submitted(flagLowered: false, flagEpoch: "replaced")
        case .unavailable: return .submitted(flagLowered: false, flagEpoch: "unavailable")
        }
    }
}

/// Coalesces only concurrent feed-answer calls for one tab. Other socket
/// commands retain their existing input-transaction behavior.
enum FeedAnswerInFlight {
    private static let lock = NSLock()
    private static var panelIDs: Set<UUID> = []

    static func begin(panelID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return panelIDs.insert(panelID).inserted
    }

    static func end(panelID: UUID) {
        lock.lock()
        panelIDs.remove(panelID)
        lock.unlock()
    }

    static func isActive(panelID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return panelIDs.contains(panelID)
    }
}
