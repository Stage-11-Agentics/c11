import Foundation

/// Append-only NDJSON log of dispatch events for one workspace. Writes ride
/// through a dedicated serial queue at `.utility` QoS so the dispatcher hot
/// path can fire-and-forget; tests and shutdown paths use `flush()` to block
/// until the queue drains.
///
/// Schema matches `docs/c11-messaging-primitive-design.md` §6. Event types:
/// `received`, `resolved`, `copied`, `handler`, `rejected`, `cleaned`,
/// `replayed`, `gc`.
final class MailboxDispatchLog {

    let url: URL

    private let queue: DispatchQueue
    private var fileHandle: FileHandle?

    init(url: URL, label: String = "com.stage11.c11.mailbox.log") {
        self.url = url
        self.queue = DispatchQueue(label: label, qos: .utility)
    }

    deinit {
        try? fileHandle?.close()
    }

    /// Enqueues an append on the log queue; returns immediately.
    func append(_ event: Event, now: Date = Date()) {
        let line = Self.serialize(event: event, at: now)
        queue.async { [weak self] in
            self?.writeLine(line)
        }
    }

    /// One diagnostic per native attempt, independent of its envelope count.
    /// Called by the broker's failure worker; both log writes are asynchronous.
    func recordNativeFailure(_ diagnostic: MailboxNativeDoorbell.FailureDiagnostic, workspaceID: UUID) {
        append(.nativeUnconfirmed(diagnostic))
        EventEmitter.shared.emitMailboxNativeUnconfirmed(workspace: workspaceID, diagnostic: diagnostic)
    }

    /// Blocks until all previously-enqueued appends have completed.
    func flush() {
        queue.sync { }
    }

    // MARK: - Event model

    enum Event {
        case nativeUnconfirmed(MailboxNativeDoorbell.FailureDiagnostic)
        case received(id: String, from: String, to: String?, topic: String?)
        case resolved(id: String, recipients: [String], requestedRecipient: String? = nil, recipientPanelIds: [String] = [])
        /// `delivery` and `deliverySource` (C11H-445): the recipient's
        /// delivery when the copy landed and whether the panel set it
        /// (`explicit`) or c11 chose it (`default`, `doorbell_off`, `none`).
        case copied(id: String, recipient: String, recipientUsageLimit: String? = nil, recipientPanel: UUID? = nil, recipientWorkspace: UUID? = nil, delivery: String? = nil, deliverySource: String? = nil)
        case handler(
            id: String,
            recipient: String,
            handler: String,
            outcome: HandlerOutcome,
            bytes: Int?,
            elapsedMs: Int?,
            reason: String?,
            route: String? = nil,
            nativeRoute: String? = nil,
            nativeFailure: String? = nil,
            recipientPanel: UUID? = nil,
            nativeState: String? = nil,
            /// C11H-237: why a closed gate holds the mail (`journal_turn`,
            /// `working_edge`) and since when, so `mailbox status` can say it.
            hold: String? = nil,
            holdSince: Date? = nil,
            /// C11H-305: why a doorbell line was not taken (`no_turn_start`,
            /// `composer_holds_text`, `dialog`, `return_cut`), on its `stranded` row.
            why: String? = nil
        )
        case rejected(id: String?, reason: String)
        case cleaned(id: String)
        case replayed(id: String)
        case gc(tempFilesRemoved: Int)
        /// The stdin push could not claim an envelope from the inbox; it
        /// stays in the inbox root and nothing was typed. Logged as a
        /// `handler` event (outcome `claim_failed`) carrying the errno.
        case claimFailed(id: String, recipient: String, errno: Int32)
        /// A held ring looked at the composer again and scheduled its next
        /// look. Logged as a `handler` event (outcome `doorbell_recheck`)
        /// with `reason` and `next_ms`, one line per look.
        case doorbellRecheck(id: String, recipient: String, reason: String, nextMs: Int, recipientPanel: UUID? = nil,
                             hold: String? = nil, holdSince: Date? = nil)
    }

    /// Dispatcher-observable outcomes for a single handler invocation.
    ///
    /// - `ok`: handler signalled success (bytes written, silent drop, etc.).
    /// - `timeout`: dispatcher gave up waiting for the handler Task. This
    ///   is a reporting bound — the handler closure may still be running;
    ///   see `StdinMailboxHandler` docs for the honest story.
    /// - `closed`: recipient surface is not available (missing, wrong
    ///   panel type, etc.). Emitted by the stdin handler when the surface
    ///   lookup fails.
    /// - `eio`: the dispatcher itself failed to stage the envelope for the
    ///   handler — inbox write failure or unknown handler name. Not the
    ///   same as "real PTY write errno 5"; Stage 2 does not propagate
    ///   PTY write errors (follow-up; see plan risks).
    ///
    /// C11-144 delivery-safety lifecycle (all emitted as `handler` events with
    /// handler="stdin" so a buffered message's full path is visible in
    /// `c11 mailbox trace <id>` — never a silent drop):
    /// - `buffered`: the recipient was not ready (an agent mid-turn, an
    ///   operator draft, or no interactive agent reading the terminal); the
    ///   framed block was queued for the agent's next prompt edge.
    /// - `flushed`: a previously-buffered block was injected at the agent's
    ///   next prompt edge.
    /// - `expired`: a buffered block dropped because no agent was left to
    ///   read it (the tab returned to a shell prompt, or the agent exited or
    ///   lost the terminal); the filesystem inbox + `recv --drain` floor
    ///   still holds it.
    /// - `evicted`: a buffered block was dropped because the per-surface buffer
    ///   cap was exceeded (oldest-first; inbox floor still holds it).
    ///
    /// The previously-declared `.epipe` variant was never produced and
    /// was removed in review cycle 1 rework.
    enum HandlerOutcome: String {
        case ok, timeout, eio, closed
        case buffered, flushed, expired, evicted
        /// The stdin push found the envelope already claimed (a `recv
        /// --drain` took it first), so nothing was typed.
        case skipped
        /// The push could not claim the envelope (see `Event.claimFailed`).
        case claimFailed = "claim_failed"
        /// The invitation was started or submitted. `reason` is `started`
        /// or `submitted`.
        case doorbell
        /// The ring did not happen. `reason` says why.
        case doorbellSkipped = "doorbell_skipped"
        /// The panel already used its ring attempts for this window.
        case doorbellCapped = "doorbell_capped"
        /// The invitation was not submitted. `reason` is the feed-answer code.
        case doorbellFailed = "doorbell_failed"
        /// A held ring looked again. `reason` is `draft`, `unknown_prompt`,
        /// `stranded` or `input_paused`; `next_ms` is the delay to the next
        /// look. `line_cleared` (C11-710) is the look after c11 cleared its
        /// own doorbell line.
        case doorbellRecheck = "doorbell_recheck"
    }

    // MARK: - File I/O

    private func writeLine(_ line: String) {
        do {
            if fileHandle == nil {
                let parent = url.deletingLastPathComponent()
                try FileManager.default.createDirectory(
                    at: parent,
                    withIntermediateDirectories: true
                )
                // O_APPEND: every write lands at the current end, so a drain's
                // `claimed` row (MailboxClaimLog) and these rows never overwrite
                // each other the way a cached seek-to-end offset would.
                let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
                fileHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            }
            if let data = line.data(using: .utf8) {
                try fileHandle?.write(contentsOf: data)
            }
        } catch {
            // Best-effort: on failure, drop the handle so the next call retries
            // from scratch. Log write failures are intentionally silent — the
            // dispatcher must not block on observability.
            try? fileHandle?.close()
            fileHandle = nil
        }
    }

    // MARK: - Serialization

    /// Emits one NDJSON line (trailing '\n'). Keys sort-encoded so tails are
    /// stable across runs. Omits nil fields rather than encoding `null`.
    static func serialize(event: Event, at now: Date) -> String {
        var payload: [String: Any] = [
            "ts": formatTimestamp(now),
        ]
        switch event {
        case .nativeUnconfirmed(let diagnostic):
            payload.merge(diagnostic.payload) { _, new in new }
            payload["event"] = "native_unconfirmed"
        case .received(let id, let from, let to, let topic):
            payload["event"] = "received"
            payload["id"] = id
            payload["from"] = from
            if let to { payload["to"] = to }
            if let topic { payload["topic"] = topic }
        case .resolved(let id, let recipients, let requestedRecipient, let recipientPanelIds):
            payload["event"] = "resolved"
            payload["id"] = id
            payload["recipients"] = recipients
            if let requestedRecipient { payload["requested_recipient"] = requestedRecipient }
            if !recipientPanelIds.isEmpty { payload["recipient_panel_ids"] = recipientPanelIds }
        case .copied(let id, let recipient, let recipientUsageLimit, let recipientPanel, let recipientWorkspace, let delivery, let deliverySource):
            payload["event"] = "copied"
            payload["id"] = id
            payload["recipient"] = recipient
            if let recipientUsageLimit { payload["recipient_usage_limit"] = recipientUsageLimit }
            if let recipientPanel { payload["recipient_panel"] = recipientPanel.uuidString.lowercased() }
            if let recipientWorkspace { payload["recipient_workspace"] = recipientWorkspace.uuidString }
            if let delivery { payload["delivery"] = delivery }
            if let deliverySource { payload["delivery_source"] = deliverySource }
        case .handler(let id, let recipient, let handler, let outcome, let bytes, let elapsedMs, let reason, let route, let nativeRoute, let nativeFailure, let recipientPanel, let nativeState, let hold, let holdSince, let why):
            payload["event"] = "handler"
            payload["id"] = id
            payload["recipient"] = recipient
            payload["handler"] = handler
            payload["outcome"] = outcome.rawValue
            if let bytes { payload["bytes"] = bytes }
            if let elapsedMs { payload["elapsed_ms"] = elapsedMs }
            if let reason { payload["reason"] = reason }
            if let route { payload["route"] = route }
            else if outcome == .doorbell { payload["route"] = "typed" }
            if let nativeRoute { payload["native_route"] = nativeRoute }
            if let nativeFailure { payload["native_failure"] = nativeFailure }
            if let nativeState { payload["native_state"] = nativeState }
            if let recipientPanel { payload["recipient_panel"] = recipientPanel.uuidString.lowercased() }
            Self.addHold(&payload, hold: hold, since: holdSince)
            if let why { payload["why"] = why }
        case .rejected(let id, let reason):
            payload["event"] = "rejected"
            if let id { payload["id"] = id }
            payload["reason"] = reason
        case .cleaned(let id):
            payload["event"] = "cleaned"
            payload["id"] = id
        case .replayed(let id):
            payload["event"] = "replayed"
            payload["id"] = id
        case .gc(let removed):
            payload["event"] = "gc"
            payload["temp_files_removed"] = removed
        case .claimFailed(let id, let recipient, let code):
            payload["event"] = "handler"
            payload["id"] = id
            payload["recipient"] = recipient
            payload["handler"] = "stdin"
            payload["outcome"] = HandlerOutcome.claimFailed.rawValue
            payload["errno"] = Int(code)
        case .doorbellRecheck(let id, let recipient, let reason, let nextMs, let recipientPanel, let hold, let holdSince):
            payload["event"] = "handler"
            payload["id"] = id
            payload["recipient"] = recipient
            payload["handler"] = "stdin"
            payload["outcome"] = HandlerOutcome.doorbellRecheck.rawValue
            payload["reason"] = reason
            payload["next_ms"] = nextMs
            if let recipientPanel { payload["recipient_panel"] = recipientPanel.uuidString.lowercased() }
            Self.addHold(&payload, hold: hold, since: holdSince)
        }

        guard
            let data = try? JSONSerialization.data(
                withJSONObject: payload,
                options: [.sortedKeys]
            ),
            let line = String(data: data, encoding: .utf8)
        else {
            return "\n"
        }
        return line + "\n"
    }

    /// A hold names a short code and, when known, its start time.
    private static func addHold(_ payload: inout [String: Any], hold: String?, since: Date?) {
        guard let hold else { return }
        payload["hold"] = hold
        if let since { payload["hold_since"] = formatTimestamp(since) }
    }

    private static func formatTimestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }
}

extension MailboxDispatchLog {
    /// A wrapper-recorded native-route state, kept only when it is a short
    /// lowercase token such as `grok_leader` or `off:no_socket`.
    static func nativeStateToken(_ raw: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789_:")
        guard !raw.isEmpty, raw.count <= 48, raw.allSatisfy({ allowed.contains($0) }) else { return nil }
        return raw
    }
}
