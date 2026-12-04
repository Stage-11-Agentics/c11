import Foundation

/// Source that captured a `ConversationRef`. Used for diagnostic provenance,
/// evidence strength, and same-tier reconciliation tiebreaking.
enum CaptureSource: String, Codable, Sendable {
    case hook
    /// Exact identity read by the target agent's own tool subprocess from
    /// its runtime environment (for Codex, `CODEX_THREAD_ID`). Like `hook`,
    /// this is causal evidence tied to one live surface, not an inference
    /// from cwd or transcript timestamps.
    case runtimeEnv
    case scrape
    case wrapperClaim
    case manual
}

/// Strength of the evidence that associated an exact conversation id with a
/// surface. Ownership decisions use this tier before timestamps: inferred
/// evidence can never displace causal evidence, however new it is.
enum CaptureEvidenceTier: Int, Sendable, Comparable {
    case placeholder = 0
    case inferred = 1
    case causal = 2

    static func < (lhs: CaptureEvidenceTier, rhs: CaptureEvidenceTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Typed, persisted reason an otherwise exact ref is not globally owned.
///
/// This is deliberately orthogonal to `ConversationState`: quarantining sets
/// lifecycle state to `.unknown`, which keeps every existing strategy fail-
/// closed without adding a new enum case to all downstream strategy switches.
/// The optional field is backwards-compatible with pre-C11-206 snapshots.
enum ConversationQuarantineReason: String, Codable, Sendable, Equatable {
    case duplicateInferredIdentity = "duplicate_inferred_identity"
    case conflictingCausalIdentity = "conflicting_causal_identity"
    case displacedByCausalOwner = "displaced_by_causal_owner"
    case sameCwdWithoutCausalIdentity = "same_cwd_without_causal_identity"
    case ambiguousGlobalAssignment = "ambiguous_global_assignment"
}

/// Lifecycle state of a `ConversationRef`.
///
/// - `alive`: TUI is running and the strategy has confidence the ref is
///   the active conversation.
/// - `suspended`: c11 is shutting down or has shut down cleanly; resume
///   on next launch is expected.
/// - `tombstoned`: explicitly ended (operator action, or scrape confirmed
///   the session file is gone for a strategy that can be confident — e.g.
///   Claude with hook history). Not auto-resumable.
/// - `unknown`: the strategy cannot classify this ref; resume() returns
///   `.skip` until pull-scrape promotes it. Resting state for refs found
///   after a crash, ambiguous Codex matches, etc.
/// - `unsupported`: ref kind not registered in this binary's strategy
///   registry. Retain (don't tombstone) so a future c11 release with the
///   strategy can promote it.
enum ConversationState: String, Codable, Sendable {
    case alive
    case suspended
    case tombstoned
    case unknown
    case unsupported
}

/// Persistable pointer to a continuation of agent work. Owned by c11,
/// lives across TUI process death, opaque-id keyed to a per-kind strategy.
///
/// `cwd` is core (not payload) — universal for local-process software-
/// engineering agents and load-bearing for the Codex scrape filter; nil
/// for cloud/remote/MCP strategies that don't have a meaningful cwd.
///
/// `placeholder` is `true` while only a wrapper-claim has been seen and
/// the real id has not been resolved yet. Strategies must replace before
/// any ResumeAction is emitted; `resume()` returns `.skip` if placeholder
/// remains true.
///
/// `diagnosticReason` is populated on every update so operators can answer
/// "why did this pane resume that session?" without instrumentation.
struct ConversationRef: Codable, Sendable, Equatable {
    var kind: String
    var id: String
    var placeholder: Bool
    var cwd: String?
    var capturedAt: Date
    /// Identity capture, distinct from lifecycle updates to `capturedAt`.
    /// Optional for snapshots written before this provenance was recorded.
    var identityCapturedAt: Date? = nil
    var capturedVia: CaptureSource
    var state: ConversationState
    var quarantineReason: ConversationQuarantineReason?
    var diagnosticReason: String?
    var payload: [String: PersistedJSONValue]?
    /// A SessionEnd observed while this exact conversation was live. Unlike
    /// generic `.unknown`, this can be ordered against hc's root end time.
    var sessionEndedAt: Date? = nil
    /// C11-586: where the agent's own hook said this conversation's
    /// transcript is. Recovery stats this file first: `cwd` only leads to a
    /// transcript under the default config folder. Never read for its text.
    var transcriptPath: String? = nil
    /// C11-586: the agent process that reported this conversation, as an
    /// opaque token (its PID and start time). Two conversations with one
    /// token are one agent that changed conversation (a cleared context, a
    /// session picked inside the agent), not a new agent in the panel.
    var agentRun: String? = nil

    init(
        kind: String,
        id: String,
        placeholder: Bool = false,
        cwd: String? = nil,
        capturedAt: Date = Date(),
        capturedVia: CaptureSource,
        state: ConversationState,
        quarantineReason: ConversationQuarantineReason? = nil,
        diagnosticReason: String? = nil,
        payload: [String: PersistedJSONValue]? = nil
    ) {
        self.kind = kind
        self.id = id
        self.placeholder = placeholder
        self.cwd = cwd
        self.capturedAt = capturedAt
        self.identityCapturedAt = capturedAt
        self.capturedVia = capturedVia
        self.state = state
        self.quarantineReason = quarantineReason
        self.diagnosticReason = diagnosticReason
        self.payload = payload
    }
}

/// C11-586: the mailbox identity (`mailbox.address` and the keys beside it)
/// one conversation's agent gave its panel, kept while that agent is not the
/// one running there. It goes back to the panel only when that same
/// conversation reports live in it again; any other agent sets its own.
struct HeldMailboxIdentity: Codable, Sendable, Equatable {
    var kind: String
    var id: String
    var keys: [String: String]

    func belongs(to ref: ConversationRef) -> Bool {
        !ref.placeholder && ref.kind == kind && ref.id.lowercased() == id.lowercased()
    }
}

/// Surface ↔ Conversation mapping persisted on each `SessionPanelSnapshot`.
/// v1 only ever populates `active`; `history` is written explicitly as an
/// empty array (not omitted) so JSON output is stable across v1/v2.
struct PanelConversations: Codable, Sendable, Equatable {
    var active: ConversationRef?
    var history: [ConversationRef]
    /// C11-586: mailbox identity taken off the panel when the agent that set
    /// it stopped being the panel's agent, newest last, one entry per
    /// conversation. Optional, so older snapshots decode without it.
    var heldMailboxIdentities: [HeldMailboxIdentity]? = nil

    /// Keep `keys` for a conversation, on top of what is already kept for it.
    mutating func hold(_ keys: [String: String], kind: String, id: String) {
        guard !keys.isEmpty else { return }
        var all = heldMailboxIdentities ?? []
        var entry = HeldMailboxIdentity(kind: kind, id: id, keys: [:])
        if let index = all.firstIndex(where: { $0.kind == kind && $0.id.lowercased() == id.lowercased() }) {
            entry = all.remove(at: index)
        }
        entry.keys.merge(keys) { _, new in new }
        all.append(entry)
        heldMailboxIdentities = Array(all.suffix(Self.heldIdentityLimit))
    }

    /// Remove and return what is kept for `ref`'s conversation.
    mutating func releaseHeld(for ref: ConversationRef) -> HeldMailboxIdentity? {
        guard var all = heldMailboxIdentities, let index = all.firstIndex(where: { $0.belongs(to: ref) }) else { return nil }
        let entry = all.remove(at: index)
        heldMailboxIdentities = all.isEmpty ? nil : all
        return entry
    }

    /// A panel that has seen more agents than this forgets the oldest hold.
    static let heldIdentityLimit = 8

    init(active: ConversationRef? = nil, history: [ConversationRef] = []) {
        self.active = active
        self.history = history
    }

    static let empty = PanelConversations(active: nil, history: [])
}

extension CaptureSource {
    var evidenceTier: CaptureEvidenceTier {
        switch self {
        case .hook, .runtimeEnv:
            return .causal
        case .scrape, .manual:
            return .inferred
        case .wrapperClaim:
            return .placeholder
        }
    }

    var isCausal: Bool { evidenceTier == .causal }

    /// Tiebreaker priority used by `ConversationStore` reconciliation
    /// when two writes carry close `capturedAt` timestamps. Higher wins.
    var priority: Int {
        switch self {
        case .runtimeEnv:   return 5
        case .hook:         return 4
        case .scrape:       return 3
        case .manual:       return 2
        case .wrapperClaim: return 1
        }
    }
}

extension ConversationRef {
    var identityCaptureTime: Date { identityCapturedAt ?? capturedAt }

    mutating func updateLifecycleTimestamp(_ at: Date) {
        // Latch a legacy snapshot's capture time before its first update.
        identityCapturedAt = identityCaptureTime
        capturedAt = at
    }

    var isQuarantined: Bool { quarantineReason != nil }

    /// The same exact conversation: both real ids, one kind, one id.
    func isSameConversation(as other: ConversationRef) -> Bool {
        !placeholder && !other.placeholder && !id.isEmpty && kind == other.kind
            && id.lowercased() == other.id.lowercased()
    }

    /// C11-586: what a later report of the same conversation never changes.
    ///
    /// Claude files a transcript under the folder the session started in, for
    /// the session's whole life, and a resume must start there. A later
    /// report (a `compact` or `resume` SessionStart) carries the folder the
    /// agent is working in now, which is not that folder once the agent has
    /// changed directory. So the first folder known stays. The transcript
    /// path a hook reports is built from that same current folder, so the
    /// first one recorded stays too: it is the one closest to the start.
    mutating func inheritFixedFacts(from known: ConversationRef) {
        // Only the agent's own report fixes the folder; a scrape's guess does not outrank a later hook.
        if kind == "claude-code", known.capturedVia.isCausal, let start = known.cwd, !start.isEmpty { cwd = start }
        if let recorded = known.transcriptPath { transcriptPath = recorded }
        if agentRun == nil { agentRun = known.agentRun }
    }

    /// Causal exact refs are the only refs allowed to resolve duplicate or
    /// same-cwd ownership. A quarantined causal claim remains causal evidence
    /// for conflict detection, but is not an eligible owner until a later
    /// non-conflicting report refreshes it.
    var hasCausalExactEvidence: Bool {
        !placeholder && capturedVia.isCausal
    }

    var isEligibleCausalOwner: Bool {
        hasCausalExactEvidence && !isQuarantined
    }
}
