import Foundation

/// Pure Claude hook → journal draft. No owner lookup, no transcript read, no payload copy.
enum ClaudeHookMapping {
    /// C11-586: a Claude run that an agent started from its own tools (a
    /// `claude -p` under a Codex or Grok seat) is not its panel's
    /// conversation. The wrapper names the agent it was started under in
    /// `C11_AGENT_PARENT_PID`, only for a run that does not read its terminal.
    static func isRunUnderPanelAgent(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard let parent = pid("C11_AGENT_PARENT_PID", in: environment) else { return false }
        return interactiveAgentPID(environment: environment) == nil
            && parent != pid("CMUX_CLAUDE_PID", in: environment)
    }

    /// The interactive agent process a report comes from: the PID its c11
    /// wrapper exported, which the agent's hooks and tools inherit.
    static func interactiveAgentPID(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int32? {
        pid("C11_AGENT_INTERACTIVE_PID", in: environment)
    }

    private static func pid(_ key: String, in environment: [String: String]) -> Int32? {
        guard let raw = environment[key], let value = Int32(raw.trimmingCharacters(in: .whitespaces)),
              value > 1 else { return nil }
        return value
    }

    static func map(subcommand: String, object: [String: Any]) -> JournalDraft? {
        let tool = object["tool_name"] as? String
        let parentSession = opaque(object["session_id"] as? String)
        let kind: JournalKind
        let native: String
        var session = parentSession
        var isChild = false
        var request = requestID(subcommand, object)
        switch subcommand {
        case "session-start", "active":
            // C11H-322: a `compact` start fires mid-turn after auto-compaction,
            // in the process that is already running. It says nothing the
            // journal can use, and a verified start puts its session at the
            // prompt, so it records nothing.
            guard (object["source"] as? String) != "compact" else { return nil }
            kind = .sessionStarted
            native = "SessionStart"
        case "session-end":
            kind = .sessionEnded
            native = "SessionEnd"
        case "prompt-submit":
            kind = .turnStarted
            native = "UserPromptSubmit"
            request = nil
        case "stop", "idle":
            kind = .turnCompleted
            native = "Stop"
        case "pre-tool-use":
            kind = tool == "AskUserQuestion" ? .questionRequested : (tool == "ExitPlanMode" ? .planReviewRequested : .stateChanged)
            native = "PreToolUse"
        case "post-tool-use":
            native = "PostToolUse"
            if tool == "AskUserQuestion" || tool == "ExitPlanMode" {
                guard request != nil else { return nil }
                kind = .attentionResolved
            } else {
                kind = .stateChanged
            }
        case "notification", "notify":
            kind = (object["notification_type"] as? String) == "permission_prompt" ? .approvalRequested : .stateChanged
            native = "Notification"
        case "stop-failure":
            kind = .errorReported
            native = "StopFailure"
        case "permission-request":
            if tool == "AskUserQuestion" || tool == "ExitPlanMode" { return nil }
            kind = .approvalRequested
            native = "PermissionRequest"
        case "subagent-start", "subagent-stop":
            kind = subcommand == "subagent-start" ? .childSpawned : .childCompleted
            native = "other"
            isChild = true
            session = opaque(object["agent_id"] as? String)
        case "pre-compact":
            kind = .stateChanged
            native = "other"
        default:
            return nil
        }
        var draft = JournalDraft(
            kind: kind,
            emittedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
            sessionID: session,
            agentKind: "claude-code",
            isChild: isChild,
            parentSessionID: isChild ? parentSession : nil,
            source: .hook,
            adapter: .claudeHook,
            nativeEvent: native
        )
        // SessionEnd is session-scoped. Claude may include a prompt_id that
        // belongs to a later prompt; carrying it would make the reducer reject
        // the end as stale against the session's last committed turn.
        // C11-751: a subagent's tool hooks carry `agent_id` and the prompt id
        // of the turn that launched it, also after that turn has ended and
        // later ones have run. That id says nothing about the turn the panel's
        // own agent is in, so it is left out (`JournalReducer` reads a new
        // prompt id from the agent itself as a turn it started).
        let fromSubagent = !isChild && opaque(object["agent_id"] as? String) != nil
        draft.turnID = kind == .sessionEnded || fromSubagent ? nil : opaque(object["prompt_id"] as? String)
        draft.requestID = request
        if kind == .attentionResolved { draft.resolution = .resumed }
        if kind == .errorReported { draft.reasonCode = .sessionFailure }
        if kind == .stateChanged {
            draft.signal = native == "PreToolUse" || native == "PostToolUse" ? .toolActivity : .observation
        }
        if native == "PreToolUse" || native == "PostToolUse" || native == "PermissionRequest" {
            draft.toolClass = tool == "AskUserQuestion" ? .askUserQuestion : (tool == "ExitPlanMode" ? .exitPlanMode : .other)
        }
        do {
            try draft.validate()
            return draft
        } catch {
            return nil
        }
    }

    /// Ask continuation emits nothing without a usable id. Other hooks keep the event and leave the id null.
    private static func requestID(_ subcommand: String, _ object: [String: Any]) -> String? {
        switch subcommand {
        case "pre-tool-use", "post-tool-use", "permission-request":
            return opaque(object["tool_use_id"] as? String)
        default:
            return nil
        }
    }

    /// Same opaque rule JournalDraft.validate uses. Over-long or non-structural text becomes absent.
    private static func opaque(_ value: String?, limit: Int = 128) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= limit,
              value.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 && $0 != 47 && $0 != 92 }) else { return nil }
        return value
    }
}
