import Foundation

/// Exact resume for DeepSeek Harness (`dsh web`). c11's bundled plugin pushes
/// the session id once dsh has stored the session on disk; a panel with
/// nothing said in it stays a placeholder. dsh has no resume flag for this
/// profile, so the id travels in `C11_DSH_SESSION`, which the plugin reads at
/// boot and reopens.
struct DshStrategy: ConversationStrategy {
    let kind: String = "dsh"
    static let sessionDirectoryPayloadKey = "session_directory_path"

    init() {}

    func capture(inputs: ConversationStrategyInputs) -> ConversationRef? {
        if let push = inputs.push,
           !push.placeholder,
           push.capturedVia.isCausal,
           isValidDshSessionId(push.id) {
            return push
        }
        return inputs.wrapperClaim
    }

    func resume(ref: ConversationRef) -> ResumeAction {
        guard !ref.placeholder else { return .skip(reason: "fresh-launch-only") }
        guard ref.state == .alive || ref.state == .suspended else {
            return .skip(reason: "state=\(ref.state.rawValue) not auto-resumable")
        }
        guard isValidDshSessionId(ref.id) else { return .skip(reason: "invalid id grammar") }
        if let refusal = conversationResumeCwdRefusal(ref.cwd) { return refusal }
        var command = LaunchEnvironmentPrefix.inserting(
            "C11_DSH_SESSION=\(conversationShellQuote(ref.id))",
            into: withAutoApprove("dsh web --no-open --port 0")
        )
        // dsh takes its working folder from where it starts.
        if let cwd = ref.cwd?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cwd.isEmpty, isValidClaudeSessionProjectDir(cwd) {
            command = "cd \(conversationShellQuote(cwd)) && \(command)"
        }
        return .typeCommand(text: command, submitWithReturn: true)
    }

    func isValidId(_ id: String) -> Bool {
        isValidDshSessionId(id)
    }

    func transcriptExists(for ref: ConversationRef, filesystem: ConversationFilesystem) -> Bool? {
        guard isValidDshSessionId(ref.id) else { return false }
        guard case .string(let path)? = ref.payload?[Self.sessionDirectoryPayloadKey],
              !path.isEmpty else { return nil }
        return filesystem.fileExists(atPath: path)
    }
}
