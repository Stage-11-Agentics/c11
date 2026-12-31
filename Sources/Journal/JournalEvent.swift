import Foundation

// Structural lifecycle evidence only. Never add a free-form payload to this type.
enum JournalError: String, Error {
    case invalidEvent = "invalid_event"
    case expired
    case conflict = "idempotency_conflict"
    case busy = "journal_busy"
    case full = "journal_full"
    case unavailable = "storage_unavailable"
    case unsupportedVersion = "unsupported_version"
}

enum JournalKind: String, Codable, CaseIterable, Sendable {
    case sessionStarted = "agent.session.started", sessionEnded = "agent.session.ended"
    case turnStarted = "agent.turn.started", turnCompleted = "agent.turn.completed"
    case turnInterrupted = "agent.turn.interrupted"
    case childSpawned = "agent.child.spawned", childCompleted = "agent.child.completed", childFailed = "agent.child.failed"
    case approvalRequested = "agent.approval.requested", questionRequested = "agent.question.requested"
    case planReviewRequested = "agent.plan_review.requested", errorReported = "agent.error.reported"
    case stateChanged = "agent.state.changed", idleObserved = "agent.idle.observed"
    case attentionResolved = "agent.attention.resolved", messagePublished = "agent.message.published"
}

enum JournalSource: String, Codable, Sendable {
    case hook, plugin, transcript, screen, shell, keypress, selfReport = "self_report", c11
    var rank: Int {
        switch self {
        case .hook: return 60
        case .plugin: return 50
        case .transcript: return 40
        case .screen: return 30
        case .shell: return 20
        case .keypress, .selfReport: return 10
        case .c11: return 0
        }
    }
}

enum JournalAdapter: String, Codable, Sendable {
    /// Root OSC 7501 facts retained by the owning hc, not a provider transcript.
    case hcStatus = "hc_status"
    case claudeHook = "claude_hook", opencodePlugin = "opencode_plugin", piPlugin = "pi_plugin"
    case dshPlugin = "dsh_plugin"
    case codexNotify = "codex_notify", codexTranscript = "codex_transcript", grokTranscript = "grok_transcript"
    /// Claude's transcript supplies Esc interrupts and recorded terminal usage limits.
    case claudeTranscript = "claude_transcript"
    case shell, keypress, selfReport = "self_report", c11
    var source: JournalSource {
        switch self {
        case .claudeHook, .codexNotify: return .hook
        case .opencodePlugin, .piPlugin, .dshPlugin, .hcStatus: return .plugin
        case .codexTranscript, .grokTranscript, .claudeTranscript: return .transcript
        case .shell: return .shell
        case .keypress: return .keypress
        case .selfReport: return .selfReport
        case .c11: return .c11
        }
    }
    var capabilities: [String] {
        switch self {
        case .claudeHook: return ["session", "turn", "blocked", "error"]
        case .opencodePlugin: return ["session", "turn", "blocked", "error"]
        case .dshPlugin: return ["session", "turn", "interrupt", "blocked", "error"]
        case .hcStatus: return ["turn", "blocked", "error"]
        case .piPlugin, .codexNotify: return ["turn"]
        case .codexTranscript: return ["turn", "interrupt"]
        case .grokTranscript: return ["turn", "interrupt"]
        case .claudeTranscript: return ["interrupt", "error"]
        case .c11: return ["control"]
        // C11H-123: an operator's or the doorbell's Return can start a turn
        // for an agent that has no turn-start signal of its own (a Codex on
        // another machine). It never ends one, but for the Claude turn an
        // Esc took back (`ClaudeEscapedPrompt`).
        case .keypress: return ["submit"]
        default: return []
        }
    }
}

enum JournalTimeQuality: String, Codable, Sendable { case nativeLocal = "native_local", observed, missing }
enum JournalToolClass: String, Codable { case askUserQuestion = "ask_user_question", exitPlanMode = "exit_plan_mode", other }
enum JournalSignal: String, Codable {
    case hcWorking = "hc_working", hcBlocked = "hc_blocked", hcIdle = "hc_idle"
    case hcDone = "hc_done", hcError = "hc_error"
    case toolActivity = "tool_activity", operatorResponse = "operator_response", connectionLost = "connection_lost"
    case adapterGap = "adapter_gap", adapterRecovered = "adapter_recovered"
    case legacyWorking = "legacy_working", legacyIdle = "legacy_idle", observation
}
enum JournalResolution: String, Codable { case resumed, cancelled, unknown }
enum JournalReason: String, Codable { case approval, question, planReview = "plan_review", sessionFailure = "session_failure", toolFailure = "tool_failure", usageLimit = "usage_limit", observation }

/// Closed, recorded harness outcomes. Never store the provider's text here.
enum JournalUsageLimitKind: String, Codable, Sendable {
    case monthlySpend = "monthly_spend"
    case sessionUsage = "session_usage"

    var label: String {
        switch self {
        case .monthlySpend:
            return String(localized: "journal.limit.monthlySpend", defaultValue: "Monthly spend limit reached")
        case .sessionUsage:
            return String(localized: "journal.limit.sessionUsage", defaultValue: "Session usage limit reached")
        }
    }
}

/// The last failed limit turn, retained while a retry runs and cleared by its
/// successful completion. Part of the existing journal, not a second lifecycle.
struct JournalUsageLimit: Codable, Equatable {
    let kind: JournalUsageLimitKind
    let turnID: String
    let sinceMs: Int64
}

struct JournalOwner: Codable, Hashable {
    let panelID: UUID
    let agentKind: String
    let sessionID: String
    // Pinned: `journal_current.state` blobs hold these exact on-disk keys.
    enum CodingKeys: String, CodingKey {
        case panelID = "tabID", agentKind = "agentKind", sessionID = "sessionID"
    }
    // JSON is unambiguous even when an opaque session ID contains punctuation.
    var key: String { String(data: try! JSONEncoder().encode([panelID.uuidString, agentKind, sessionID]), encoding: .utf8)! }
}

struct JournalDraft: Codable, Equatable {
    var schemaVersion = 1
    var eventID = UUID()
    var kind: JournalKind
    var emittedAtMs: Int64
    var occurredAtMs: Int64? = nil
    var timeQuality: JournalTimeQuality = .missing
    var panelID: UUID? = nil
    var workspaceID: UUID? = nil
    var sessionID: String? = nil
    var agentKind: String
    var isChild = false
    var parentSessionID: String? = nil
    var source: JournalSource
    var adapter: JournalAdapter
    var adapterVersion = "1"
    var nativeEvent = "other"
    var turnID: String? = nil
    var requestID: String? = nil
    var toolClass: JournalToolClass? = nil
    var reasonCode: JournalReason? = nil
    var signal: JournalSignal? = nil
    var resolution: JournalResolution? = nil
    var usageLimit: JournalUsageLimitKind? = nil

    enum CodingKeys: String, CodingKey, CaseIterable {
        case schemaVersion = "schema_version", eventID = "event_id", kind, emittedAtMs = "emitted_at_ms"
        case occurredAtMs = "occurred_at_ms", timeQuality = "time_quality", panelID = "tab_id", workspaceID = "workspace_id"
        case sessionID = "session_id", agentKind = "agent_kind", isChild = "is_child", parentSessionID = "parent_session_id"
        case source, adapter, adapterVersion = "adapter_version", nativeEvent = "native_event"
        case turnID = "turn_id", requestID = "request_id", toolClass = "tool_class", reasonCode = "reason_code", signal, resolution
        case usageLimit = "usage_limit"
    }

    var owner: JournalOwner? {
        guard let panelID, let sessionID else { return nil }
        return JournalOwner(panelID: panelID, agentKind: agentKind, sessionID: sessionID)
    }

    static func decode(_ data: Data) throws -> JournalDraft {
        guard data.count <= 4096,
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw JournalError.invalidEvent }
        // `panel_id` is accepted as input; the stored and hashed key stays `tab_id`.
        if let panel = object.removeValue(forKey: "panel_id") {
            if let tab = object["tab_id"] {
                // Both must name one panel; UUID strings compare case-insensitively.
                let tabUUID = (tab as? String).flatMap(UUID.init(uuidString:))
                let panelUUID = (panel as? String).flatMap(UUID.init(uuidString:))
                let same = tabUUID != nil ? tabUUID == panelUUID : (tab as? NSObject)?.isEqual(panel) == true
                guard same else { throw JournalError.invalidEvent }
            } else {
                object["tab_id"] = panel
            }
        }
        guard Set(object.keys).isSubset(of: Set(CodingKeys.allCases.map(\.rawValue))) else { throw JournalError.invalidEvent }
        for (key, value) in ["time_quality": "missing", "is_child": false, "adapter_version": "1", "native_event": "other"] as [String: Any] where object[key] == nil {
            object[key] = value
        }
        let normalized = try JSONSerialization.data(withJSONObject: object)
        guard let draft = try? JSONDecoder().decode(Self.self, from: normalized) else { throw JournalError.invalidEvent }
        try draft.validate()
        return draft
    }

    func validate() throws {
        func opaque(_ s: String?, _ limit: Int = 128) -> Bool {
            guard let s else { return true }
            return !s.isEmpty && s.utf8.count <= limit && s.utf8.allSatisfy { $0 >= 33 && $0 <= 126 && $0 != 47 && $0 != 92 }
        }
        let nativeNames: Set<String> = ["other", "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "StopFailure", "Notification", "PermissionRequest", "session.created", "session.ended", "session.status", "session.idle", "session.error", "permission.asked", "permission.replied", "question.asked", "question.replied", "question.rejected", "chat.message", "agent_start", "agent_settled", "agent-turn-complete", "turn.started", "turn.completed", "turn.interrupted", "turn.failed", "connection_lost", "operator_response", "adapter_gap", "adapter_recovered"]
        guard schemaVersion == 1 else { throw JournalError.unsupportedVersion }
        guard source == adapter.source, emittedAtMs >= 0, occurredAtMs.map({ $0 >= 0 }) ?? true,
              (occurredAtMs == nil) == (timeQuality == .missing),
              (panelID == nil) == (workspaceID == nil),
              opaque(agentKind, 64), agentKind.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 || $0 == 45 }),
              opaque(sessionID), opaque(parentSessionID), opaque(turnID), opaque(requestID),
              opaque(adapterVersion, 64), adapterVersion.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }), nativeNames.contains(nativeEvent),
              signal == nil || kind == .stateChanged,
              resolution == nil || kind == .attentionResolved else { throw JournalError.invalidEvent }
        if reasonCode == .usageLimit || usageLimit != nil {
            guard kind == .errorReported, reasonCode == .usageLimit, usageLimit != nil,
                  agentKind == "claude-code", adapter == .claudeTranscript,
                  nativeEvent == "turn.failed", turnID != nil, !isChild else { throw JournalError.invalidEvent }
        }
        guard try canonicalData().count <= 4096 else { throw JournalError.invalidEvent }
    }

    func canonicalData() throws -> Data {
        let encoded = try JSONEncoder().encode(self)
        var object = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        for key in CodingKeys.allCases where object[key.rawValue] == nil { object[key.rawValue] = NSNull() }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

/// Versioned parser evidence for comparing a provider's own timestamps within
/// one adapter/session clock. The version is persisted with each transcript
/// draft so a future parser or clock-format change cannot inherit this clock.
enum JournalNativeClockEvidence {
    static let codexTranscriptVersion = "codex-rollout-clock-v1"
    static let grokTranscriptVersion = "grok-events-clock-v1"
    static let claudeTranscriptVersion = "claude-transcript-clock-v1"

    static func adapterVersion(for adapter: JournalAdapter) -> String? {
        switch adapter {
        case .codexTranscript: return codexTranscriptVersion
        case .grokTranscript: return grokTranscriptVersion
        case .claudeTranscript: return claudeTranscriptVersion
        default: return nil
        }
    }

    static func verifies(_ draft: JournalDraft) -> Bool {
        guard draft.source == .transcript, draft.timeQuality == .nativeLocal,
              draft.occurredAtMs != nil, draft.turnID != nil, !draft.isChild,
              adapterVersion(for: draft.adapter) == draft.adapterVersion else {
            return false
        }
        switch (draft.agentKind, draft.adapter, draft.nativeEvent, draft.kind) {
        case ("codex", .codexTranscript, "turn.started", .turnStarted),
             ("codex", .codexTranscript, "turn.completed", .turnCompleted),
             ("codex", .codexTranscript, "turn.interrupted", .turnInterrupted),
             ("grok", .grokTranscript, "turn.started", .turnStarted),
             ("grok", .grokTranscript, "turn.completed", .turnCompleted),
             ("grok", .grokTranscript, "turn.interrupted", .turnInterrupted),
             ("claude-code", .claudeTranscript, "turn.interrupted", .turnInterrupted),
             ("claude-code", .claudeTranscript, "turn.failed", .errorReported):
            return true
        default:
            return false
        }
    }

    static func watermarkKey(for draft: JournalDraft) -> String? {
        guard verifies(draft) else { return nil }
        return "\(draft.adapter.rawValue):\(draft.adapterVersion)"
    }
}

enum JournalPhase: String, Codable { case unknown, working, blocked, idle, error }
enum JournalConfirmation: String, Codable { case confirmed, unconfirmed }
enum JournalConnection: String, Codable { case live, disconnected, unknown }
enum JournalHealth: String, Codable { case ok, degraded }
enum JournalEffect: String, Codable { case applied, duplicateEvidence = "duplicate_evidence", stale, unattributed, child, advisory, observation }

/// Kernel identity captured while a genuine lifecycle hook is authenticated.
/// Optional in the existing baseline JSON: older baselines remain historical.
struct JournalRuntimeIdentity: Codable, Equatable, Sendable {
    let pid: Int32
    let startTimeMicroseconds: UInt64
}

/// Captured by the socket worker from the kernel while an authenticated
/// SessionEnd hook is still running. Never accepted from a draft or spool.
struct JournalRootExitWitness: Codable, Equatable, Sendable {
    let coreID: String
    let terminalAddress: String
}

struct JournalSnapshot: Codable, Equatable {
    var owner: JournalOwner
    var workspaceID: UUID?
    var phase: JournalPhase = .unknown
    var reason: JournalReason? = nil
    var requestID: String? = nil
    var turnID: String? = nil
    var turnOutcome: String? = nil
    var source: JournalSource = .c11
    var adapter: JournalAdapter = .c11
    var rank = 0
    var sinceMs: Int64 = 0
    var observedAtMs: Int64 = 0
    var observedTickNs: UInt64 = 0
    var appInstanceID: UUID
    var lastSequence: Int64 = 0
    var nativeWatermarks: [String: Int64] = [:]
    var terminalBarrier = false
    var terminalRank = 0
    var confirmation: JournalConfirmation = .unconfirmed
    var connection: JournalConnection = .unknown
    var health: JournalHealth = .ok
    var timingUncertain = false
    var lastLiveSequence: Int64 = 0
    var lastLiveEmittedAtMs: Int64 = 0
    var modelID: String? = nil
    var runtimeIdentity: JournalRuntimeIdentity? = nil
    /// Hook time, not delivery time: a delayed SessionEnd must not make an
    /// agent that exited before a root signal look like its victim.
    var sessionEndedAtMs: Int64? = nil
    var sessionEndedRootExit: JournalRootExitWitness? = nil
    var usageLimit: JournalUsageLimit? = nil
    /// C11-751: the turn ids this panel's journal has moved on from, oldest first, bounded
    /// (`ClaudeSelfStartedTurn.rememberedTurns`). A hook that names one of them is a late one.
    var pastTurnIDs: [String]? = nil
    var isHistorical: Bool { confirmation == .unconfirmed || connection != .live }
    var paintsAttention: Bool { phase == .blocked || phase == .error || usageLimit != nil }
    func isFresh(at now: Int64) -> Bool { now >= observedAtMs && now - observedAtMs <= 30_000 }

    /// The fields any workspace view reads (`SidebarActivityProjector`,
    /// `PanelActivityResolver`, fleet rows). `Workspace.setJournalSnapshot`
    /// republishes only when these change.
    struct Presentation: Equatable {
        var phase: JournalPhase
        var reason: JournalReason?
        var sinceMs: Int64
        var confirmation: JournalConfirmation
        var connection: JournalConnection
        var health: JournalHealth
        var usageLimit: JournalUsageLimit?
    }

    var presentation: Presentation {
        Presentation(phase: phase, reason: reason, sinceMs: sinceMs, confirmation: confirmation,
                     connection: connection, health: health, usageLimit: usageLimit)
    }
}

struct JournalContext {
    var eligible: Bool
    /// C11-796: a live hook of a session that is not its panel's current one. Set only by the coordinator.
    var displaced = false
    /// Only the inventory consumer sets this. Socket/spool drafts cannot assert it.
    var hcStatusEvidence = false
    var historical = false
    var modelID: String? = nil
    // Set only by the bounded transcript append route after its versioned
    // parser evidence validates.
    var verifiedNativeClock = false
    // Supplied by the socket worker after kernel ancestry verification, never
    // decoded from a journal draft or from an offline spool file.
    var verifiedRuntimeIdentity: JournalRuntimeIdentity? = nil
    var sessionEndRootExit: JournalRootExitWitness? = nil

    /// Shared by the live coordinator and executable append-path tests. A
    /// provider clock is enabled only by the registered adapter/version pair.
    static func forAppend(
        draft: JournalDraft,
        eligible: Bool,
        historical: Bool = false,
        modelID: String? = nil
    ) -> Self {
        Self(eligible: eligible, historical: historical, modelID: modelID,
             verifiedNativeClock: false)
    }

    /// Only the bounded transcript producer can register its parsed provider
    /// timestamp. Generic socket and spool appends cannot opt in by supplying
    /// draft fields alone.
    static func forTranscriptAppend(
        draft: JournalDraft,
        eligible: Bool,
        historical: Bool = false,
        modelID: String? = nil
    ) -> Self {
        Self(eligible: eligible, historical: historical, modelID: modelID,
             verifiedNativeClock: JournalNativeClockEvidence.verifies(draft))
    }
}

extension JournalDraft {
    /// The owner this event may establish when its panel has none (C11-580).
    /// Only an interactive Claude session's own hook qualifies: the wrapper
    /// marks that process, a nested headless run carries no marker, and a
    /// subagent's id is not the panel's session.
    func adoptableOwner(interactivePID: Int32?) -> JournalOwner? {
        guard interactivePID != nil, source == .hook, adapter == .claudeHook,
              !isChild, kind != .sessionEnded else { return nil }
        return owner
    }
}

struct JournalEvent: Codable {
    let sequence: Int64
    let committedAtMs: Int64
    let observedTickNs: UInt64
    let appInstanceID: UUID
    let draft: JournalDraft
    let draftHash: String
    let attribution: String
    let confidenceRank: Int
    let capabilities: [String]
    let modelID: String?
    let foldVersion: Int
    let effect: JournalEffect
    let effectReason: String
    let fromPhase: JournalPhase?
    let toPhase: JournalPhase?
    let fromSinceMs: Int64?
    enum CodingKeys: String, CodingKey {
        case sequence, committedAtMs = "committed_at_ms", observedTickNs = "observed_tick_ns"
        case appInstanceID = "app_instance_id", draft, draftHash = "draft_hash", attribution
        case confidenceRank = "confidence_rank", capabilities, modelID = "model_id", foldVersion = "fold_version"
        case effect = "projection_effect", effectReason = "effect_reason"
        case fromPhase = "from_phase", toPhase = "to_phase", fromSinceMs = "from_since_ms"
    }
}

struct JournalReceipt: Codable, Equatable {
    let eventID: UUID
    let sequence: Int64
    let committedAtMs: Int64
    var replayed: Bool
    let projectionEffect: JournalEffect
    enum CodingKeys: String, CodingKey {
        case eventID = "event_id", sequence, committedAtMs = "committed_at_ms", replayed, projectionEffect = "projection_effect"
    }
}
