import Foundation
import Darwin

struct ConversationIdentity: Hashable, Sendable {
    let kind: String
    let id: String
}

enum ConversationLifecyclePayloadKey {
    static let invalidatedConversationID = "invalidated_conversation_id"
    static let expectedResumeID = "expected_resume_id"
    static let resumeExpiresAtEpochMs = "resume_expires_at_epoch_ms"
    static let openCodeTuiPID = "opencode_tui_pid"
    static let openCodeTuiProcessStartTime = "opencode_tui_process_start_time"
    static let openCodeRecoveryContextVersion = OpencodeRecoveryStoreContextKey.version
    static let openCodeRecoveryHome = OpencodeRecoveryStoreContextKey.home
    static let openCodeRecoveryXDGDataHome = OpencodeRecoveryStoreContextKey.xdgDataHome
    static let openCodeRecoveryDatabaseOverride = OpencodeRecoveryStoreContextKey.databaseOverride

    /// These fields are written only by the authenticated wrapper-claim seam.
    /// A generic hook payload must never mint or replace them.
    static let genericPushReservedKeys: Set<String> = [
        openCodeTuiPID,
        openCodeTuiProcessStartTime,
        openCodeRecoveryContextVersion,
        openCodeRecoveryHome,
        openCodeRecoveryXDGDataHome,
        openCodeRecoveryDatabaseOverride,
    ]
}

struct OwnershipAuditResult: Sendable, Equatable {
    let quarantinedSurfaceIds: [String]

    static let clean = OwnershipAuditResult(quarantinedSurfaceIds: [])
}

enum ConversationClaimResult: Sendable, Equatable {
    case accepted(ConversationRef)
    case expired
}

enum DisplayedOpenCodeCaptureResult: Sendable, Equatable {
    case accepted(ConversationRef)
    case conflict(ownerSurfaceIds: [String], preservedRef: ConversationRef?)
    case unauthorized
    case staleRouteGeneration
}

enum OpenCodeUnboundRouteResult: Sendable, Equatable {
    case accepted(ConversationRef)
    case unauthorized
    case staleRouteGeneration
}

struct OpenCodeMailboxAlias: Sendable, Equatable {
    let sessionID: String
    let ownerPanelID: UUID
}

/// Nonblocking projection of the active conversation refs used by main-thread
/// delivery gates. The actor remains the source of truth; this cache is updated
/// synchronously from its `bySurface` observer before each actor mutation ends.
struct ConversationStorePanelRefSnapshot: Sendable {
    let active: ConversationRef?
    let authenticatedOpenCodeTuiPID: Int32?
    let routeGeneration: Int64
    let routePending: Bool
    let boundRouteID: String?
    var mailboxAlias: OpenCodeMailboxAlias? = nil
}

final class ConversationStorePanelRefCache: @unchecked Sendable {
    static let shared = ConversationStorePanelRefCache()

    private let lock = NSLock()
    private var bySurface: [String: ConversationStorePanelRefSnapshot] = [:]

    private init() {}

    func update(
        surfaceId: String,
        active: ConversationRef?,
        authenticatedOpenCodeTuiPID: Int32?,
        routeGeneration: Int64,
        routePending: Bool,
        boundRouteID: String?,
        mailboxAlias: OpenCodeMailboxAlias? = nil
    ) {
        lock.lock()
        defer { lock.unlock() }
        let existing = bySurface[surfaceId]
        let openCodeV2 = active.map(Self.hasOpenCodeV2Marker) ?? false
        let preserveNewerPending = authenticatedOpenCodeTuiPID != nil
            && existing?.authenticatedOpenCodeTuiPID == authenticatedOpenCodeTuiPID
            && (existing?.routeGeneration ?? 0) > routeGeneration
        let effectiveGeneration = preserveNewerPending
            ? (existing?.routeGeneration ?? routeGeneration)
            : routeGeneration
        let effectivePending = preserveNewerPending
            ? (existing?.routePending ?? routePending)
            : (authenticatedOpenCodeTuiPID == nil && openCodeV2 ? true : routePending)
        let effectiveBoundRouteID = preserveNewerPending
            ? (existing?.boundRouteID ?? boundRouteID)
            : boundRouteID
        if active == nil && authenticatedOpenCodeTuiPID == nil {
            bySurface.removeValue(forKey: surfaceId)
            return
        }
        bySurface[surfaceId] = ConversationStorePanelRefSnapshot(
            active: active,
            authenticatedOpenCodeTuiPID: authenticatedOpenCodeTuiPID,
            routeGeneration: effectiveGeneration,
            routePending: effectivePending,
            boundRouteID: effectiveBoundRouteID,
            mailboxAlias: preserveNewerPending ? existing?.mailboxAlias : mailboxAlias
        )
    }

    func snapshot(surfaceId: UUID) -> ConversationStorePanelRefSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return bySurface[surfaceId.uuidString]
    }

    /// One inbox for authenticated views of the same OpenCode root. Neither
    /// metadata nor restored PID payloads can mint an alias. A route/claim
    /// transition clears it synchronously, and an owner's changed root makes
    /// every alias unusable before another actor capture is needed.
    func mailboxOwner(surfaceId: UUID) -> (panelID: UUID, sessionID: String, members: [UUID])? {
        lock.lock()
        defer { lock.unlock() }
        guard let view = bySurface[surfaceId.uuidString],
              view.authenticatedOpenCodeTuiPID != nil else { return nil }
        let ownerID = view.mailboxAlias?.ownerPanelID ?? surfaceId
        guard let owner = bySurface[ownerID.uuidString],
              owner.authenticatedOpenCodeTuiPID != nil, !owner.routePending,
              let root = owner.boundRouteID, let active = owner.active,
              active.kind == "opencode", !active.placeholder, active.id == root,
              active.state == .alive,
              ownerID == surfaceId || view.mailboxAlias?.sessionID == root else { return nil }
        let members = bySurface.compactMap { key, value -> UUID? in
            guard value.authenticatedOpenCodeTuiPID != nil,
                  value.mailboxAlias == OpenCodeMailboxAlias(sessionID: root, ownerPanelID: ownerID)
            else { return nil }
            return UUID(uuidString: key)
        }
        return (ownerID, root, ([ownerID] + members).sorted { $0.uuidString < $1.uuidString })
    }

    func latestRouteGeneration(surfaceId: String) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return bySurface[surfaceId]?.routeGeneration ?? 0
    }

    /// Close the typed gate as soon as a verified TUI reports a new claim or
    /// route transition, before the actor-backed write can wait or time out.
    @discardableResult
    func beginOpenCodeClaim(surfaceId: UUID, tuiPID: Int32) -> Bool {
        guard tuiPID > 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        let key = surfaceId.uuidString
        let active = bySurface[key]?.active
        bySurface[key] = ConversationStorePanelRefSnapshot(
            active: active,
            authenticatedOpenCodeTuiPID: tuiPID,
            routeGeneration: 0,
            routePending: true,
            boundRouteID: nil
        )
        return true
    }

    @discardableResult
    func beginOpenCodeRouteChange(
        surfaceId: UUID,
        tuiPID: Int32?,
        routeGeneration: Int64,
        capturesRoot: Bool,
        targetID: String
    ) -> Bool {
        guard let tuiPID, tuiPID > 0, routeGeneration > 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        let key = surfaceId.uuidString
        guard let current = bySurface[key], current.authenticatedOpenCodeTuiPID == tuiPID,
              routeGeneration >= current.routeGeneration else { return false }
        if routeGeneration > current.routeGeneration {
            bySurface[key] = ConversationStorePanelRefSnapshot(
                active: current.active,
                authenticatedOpenCodeTuiPID: current.authenticatedOpenCodeTuiPID,
                routeGeneration: routeGeneration,
                routePending: true,
                boundRouteID: nil
            )
            return true
        }
        if current.routePending { return true }
        return capturesRoot && current.boundRouteID == targetID
    }

    private static func hasOpenCodeV2Marker(_ ref: ConversationRef) -> Bool {
        ref.kind == "opencode" && ref.payload?[ConversationLifecyclePayloadKey.openCodeTuiPID] != nil
    }
}

/// Durable, c11-owned evidence that the Codex wrapper crossed an interactive
/// process boundary before attempting the bounded socket claim. The marker is
/// retained even when the live Store acknowledges the claim: until a snapshot
/// containing the new lifecycle is durable, persistence/startup must not trust
/// an older exact owner on that surface.
struct CodexLaunchBoundaryMarker: Sendable, Equatable {
    let surfaceId: String
    let boundaryAt: Date
    let expectedResumeId: String?
}

enum CodexLaunchBoundaryMarkerStore {
    private static let socketRecordPrefix = "codex-launch-boundary-socket."

    static func directoryURL(socketPath: String) -> URL {
        URL(fileURLWithPath: socketPath + ".codex-launch-boundaries", isDirectory: true)
    }

    /// Read only c11-owned marker metadata: surface UUID, boundary timestamp,
    /// and optional expected resume UUID. No transcript content is involved.
    static func load(
        socketPath: String,
        allowedSurfaceIds: Set<String>? = nil,
        fileManager: FileManager = .default,
        currentUserID: uid_t = getuid()
    ) -> [CodexLaunchBoundaryMarker] {
        let directory = directoryURL(socketPath: socketPath)
        guard isOwnedDirectory(
            atPath: directory.path,
            currentUserID: currentUserID
        ) else {
            return []
        }
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .contentModificationDateKey,
            ],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls.compactMap { url in
            let surfaceId = url.lastPathComponent
            guard UUID(uuidString: surfaceId) != nil,
                  allowedSurfaceIds?.contains(surfaceId) != false,
                  isOwnedRegularFile(
                      atPath: url.path,
                      currentUserID: currentUserID
                  ),
                  let resourceValues = try? url.resourceValues(forKeys: [
                      .isRegularFileKey,
                      .contentModificationDateKey,
                  ]),
                  resourceValues.isRegularFile == true,
                  let text = try? String(contentsOf: url, encoding: .utf8) else {
                return nil
            }
            let lines = text.components(separatedBy: .newlines)
            guard let rawEpoch = lines.first,
                  let epochSeconds = TimeInterval(rawEpoch) else {
                return nil
            }
            let rawExpected = lines.count > 1 ? String(lines[1]) : ""
            let expectedResumeId = UUID(uuidString: rawExpected) != nil
                ? rawExpected
                : nil
            return CodexLaunchBoundaryMarker(
                surfaceId: surfaceId,
                // The wrapper's portable `date +%s` payload is a readable
                // fallback only. APFS records the atomic marker write with
                // subsecond precision, which is required to order an exact
                // capture at second N + .1 before a launch at N + .9.
                boundaryAt: resourceValues.contentModificationDate
                    ?? Date(timeIntervalSince1970: epochSeconds),
                expectedResumeId: expectedResumeId
            )
        }
    }

    static func recordedSocketPathURL(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default
    ) -> URL? {
        guard let bundleIdentifier = bundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !bundleIdentifier.isEmpty,
            let stateDirectory = SocketControlSettings.stableSocketDirectoryURL(
                fileManager: fileManager
            ) else {
            return nil
        }
        let safeBundle = String(bundleIdentifier.unicodeScalars.map { scalar in
            let value = scalar.value
            let allowed = (value >= 48 && value <= 57)
                || (value >= 65 && value <= 90)
                || (value >= 97 && value <= 122)
                || scalar == "."
                || scalar == "-"
                || scalar == "_"
            return allowed ? Character(String(scalar)) : "-"
        })
        return stateDirectory.appendingPathComponent(
            socketRecordPrefix + safeBundle,
            isDirectory: false
        )
    }

    /// Persist the actual listener path after all collision/bind fallbacks.
    /// This bundle-scoped record lets the next process find markers before its
    /// own listener has started. It contains a socket path only.
    static func recordBoundSocketPath(
        _ socketPath: String,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default,
        recordURL: URL? = nil
    ) {
        let trimmed = socketPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"),
              !trimmed.contains("\n"),
              trimmed.utf8.count <= 1_024,
              let recordURL = recordURL ?? recordedSocketPathURL(
                  bundleIdentifier: bundleIdentifier,
                  fileManager: fileManager
              ) else {
            return
        }
        try? fileManager.createDirectory(
            at: recordURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? Data((trimmed + "\n").utf8).write(to: recordURL, options: .atomic)
        try? fileManager.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: recordURL.path
        )
    }

    /// At normal startup the listener has not bound yet, so
    /// `activeSocketPath(preferredPath:)` cannot reveal the prior process's
    /// fallback. Read markers from the preferred path and the prior actual
    /// bundle-scoped path, if present. A stale record is harmless: only UUID
    /// marker filenames and allowlisted marker metadata are read.
    static func loadForStartup(
        preferredSocketPath: String,
        allowedSurfaceIds: Set<String>,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fileManager: FileManager = .default,
        recordURL: URL? = nil,
        currentUserID: uid_t = getuid()
    ) -> [CodexLaunchBoundaryMarker] {
        var socketPaths = [preferredSocketPath]
        let resolvedRecordURL = recordURL ?? recordedSocketPathURL(
            bundleIdentifier: bundleIdentifier,
            fileManager: fileManager
        )
        if let resolvedRecordURL,
           isOwnedRegularFile(
               atPath: resolvedRecordURL.path,
               currentUserID: currentUserID
           ),
           let raw = try? String(contentsOf: resolvedRecordURL, encoding: .utf8),
           raw.utf8.count <= 1_025 {
            let recorded = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if recorded.hasPrefix("/"),
               !recorded.contains("\n"),
               recorded.utf8.count <= 1_024,
               !socketPaths.contains(recorded) {
                socketPaths.append(recorded)
            }
        }
        return socketPaths.flatMap {
            load(
                socketPath: $0,
                allowedSurfaceIds: allowedSurfaceIds,
                fileManager: fileManager,
                currentUserID: currentUserID
            )
        }
    }

    private static func isOwnedDirectory(
        atPath path: String,
        currentUserID: uid_t
    ) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return info.st_uid == currentUserID
            && (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
    }

    private static func isOwnedRegularFile(
        atPath path: String,
        currentUserID: uid_t
    ) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return info.st_uid == currentUserID
            && (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
    }
}

/// Whether a ref's transcript exists (`nil`: its kind cannot verify), and the
/// id it was computed for.
struct CrashTranscriptVerdict: Sendable, Equatable {
    let id: String
    let exists: Bool?
    let expectedRef: ConversationRef
    /// C11H-196: the folder the transcript says the session started in, when
    /// the ref's own cwd is missing or does not lead to it.
    var recoveredCwd: String? = nil
    /// C11H-196: when the transcript was last written, for resume order.
    var lastActivity: Date? = nil
}

struct RuntimeEnvCaptureResult: Sendable, Equatable {
    enum Outcome: String, Sendable {
        case accepted
        case idempotent
        case quarantinedConflict
    }

    let outcome: Outcome
    let ref: ConversationRef
    let affectedSurfaceIds: [String]
}

struct AppliedConversationRef: Sendable, Equatable {
    let surfaceId: String
    let ref: ConversationRef
}

struct ScrapeCaptureCommitResult: Sendable, Equatable {
    let applied: [AppliedConversationRef]
    let quarantinedSurfaceIds: [String]
}

/// Lifecycle owner for `ConversationRef`s. Single source of truth in the
/// app process; held by `Workspace` (per-workspace store).
///
/// Reconciliation rule: evidence strength wins first (causal > inferred >
/// placeholder), then `capturedAt` and source priority resolve same-tier
/// candidates.
/// `wrapperClaim` is an atomic interactive-process boundary. Plain launches
/// invalidate prior exact ownership; an explicit expected resume id preserves
/// the existing ref only on an exact match. The target process's later causal
/// report remains authoritative.
///
/// Concurrency: the store is a Swift `actor`. All sync socket handlers
/// reach it via `Task { await … }` adapters (see CLI/c11.swift).
actor ConversationStore {
    /// Per-surface mapping. v1 uses one active ref + empty history.
    private var bySurface: [String: PanelConversations] = [:] {
        didSet {
            let isShared = self === Self.shared
            // C11-586: the metadata mailbox identity moves act on (a test
            // store's own, when it set one).
            let identityMetadata = ConversationStorePolicy.isDisabled ? nil : self.identityMetadata
            guard isShared || identityMetadata != nil else { return }
            for key in Set(oldValue.keys).union(bySurface.keys) {
                let ref = bySurface[key]?.active
                if isShared {
                    ConversationStorePanelRefCache.shared.update(
                        surfaceId: key,
                        active: ref,
                        authenticatedOpenCodeTuiPID: authenticatedOpenCodeTuiPIDBySurface[key],
                        routeGeneration: openCodeRouteGenerationBySurface[key] ?? 0,
                        routePending: openCodeRoutePendingBySurface.contains(key),
                        boundRouteID: openCodeBoundRouteIDBySurface[key],
                        mailboxAlias: openCodeMailboxAliasBySurface[key]
                    )
                }
                guard oldValue[key]?.active != ref,
                      let panelID = UUID(uuidString: key) else { continue }
                guard !ConversationStorePolicy.isDisabled else { continue }
                // Another agent process in the panel: the mailbox identity
                // on it was the previous agent's.
                let move: MailboxIdentityTransition = suppressIdentityMoves
                    ? .none : MailboxIdentityTransition.between(oldValue[key]?.active, ref)
                if let identityMetadata, case .newAgent(let kind, let previous, _, _) = move {
                    let taken = move.apply(panelID: panelID, metadata: identityMetadata)
                    // Kept with the conversation that set them. A write to
                    // this property inside its own observer does not run the
                    // observer again.
                    bySurface[key]?.hold(taken, kind: kind, id: previous)
                }
                guard isShared else { continue }
                let owner = ref.flatMap { $0.isEligibleCausalOwner
                    ? JournalOwner(panelID: panelID, agentKind: $0.kind, sessionID: $0.id) : nil }
                JournalCoordinator.shared.setOwner(panelID: panelID, owner: owner)
            }
        }
    }

    /// C11-586: set while saved records are loaded; see `seed`.
    private var suppressIdentityMoves = false

    /// Socket-authenticated wrapper claims only. Persisted PID metadata marks
    /// a v2 ref for conservative routing after restart, but it is not proof
    /// that the current socket peer is still that TUI process.
    private var authenticatedOpenCodeTuiPIDBySurface: [String: Int32] = [:]
    private var openCodeRouteGenerationBySurface: [String: Int64] = [:]
    private var openCodeRoutePendingBySurface: Set<String> = []
    private var openCodeBoundRouteIDBySurface: [String: String] = [:]
    private var openCodeMailboxAliasBySurface: [String: OpenCodeMailboxAlias] = [:]

    /// Persistent terminals outlive this process. Read their current lifecycle
    /// at the commit boundary: a verdict collected before reattachment is not
    /// evidence that the terminal (or its agent) ended.
    private var permitsDeadProcessRecovery: @Sendable (String) -> Bool = { _ in true }
    /// Whether a late startup-audit result for the OLD conversation may be
    /// committed. Distinct from liveness above: a replacement terminal keeps
    /// the end evidence it replaced, which authorizes recovering that
    /// conversation but must never make a live agent eligible for the Quit
    /// and no-resume bulk mutations. Nil means the same as liveness.
    private var permitsRecoveryCommit: (@Sendable (String) -> Bool)?

    /// C11-586 test seam; see `identityMetadata`.
    fileprivate var testIdentityMetadata: PanelMetadataStore?

    private func commitsRecovery(_ surfaceId: String) -> Bool {
        (permitsRecoveryCommit ?? permitsDeadProcessRecovery)(surfaceId)
    }

    init() {}

    /// Process-wide singleton. Held outside `Workspace` because:
    /// - the CLI dispatcher resolves surface IDs across all workspaces,
    /// - the snapshot store reads/writes refs without going through a
    ///   specific workspace,
    /// - per-workspace partitioning would require duplicate seed/snapshot
    ///   code paths for no isolation benefit (surface IDs are app-unique).
    static let shared = ConversationStore()

    /// Fresh launches have no snapshot to seed, but their new persistent
    /// terminals need the same Quit policy as restored ones.
    func setDeadProcessRecoveryPolicy(
        _ policy: @escaping @Sendable (String) -> Bool,
        recoveryCommit: (@Sendable (String) -> Bool)? = nil
    ) {
        permitsDeadProcessRecovery = policy
        permitsRecoveryCommit = recoveryCommit
    }
}

/// Architecture-level kill switch (`CMUX_DISABLE_CONVERSATION_STORE=1`).
/// When set in the app's launch environment, c11 falls back to the
/// legacy `claude.session_id` reserved-metadata path (the bridge
/// already understands it); the new wrapper-claim/push/scrape paths
/// no-op.
///
/// **Removed in 0.46.0 / v1.1** alongside the legacy metadata bridge.
/// Tracked TODO marker.
enum ConversationStorePolicy {
    /// True iff the env var is set to a truthy value.
    static var isDisabled: Bool {
        guard let raw = ProcessInfo.processInfo.environment["CMUX_DISABLE_CONVERSATION_STORE"] else {
            return false
        }
        switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
        case "1", "true", "yes", "on": return true
        default: return false
        }
    }
}

extension ConversationStore {
    // MARK: - Read

    func conversations(for surfaceId: String) -> PanelConversations {
        bySurface[surfaceId] ?? .empty
    }

    func active(for surfaceId: String) -> ConversationRef? {
        bySurface[surfaceId]?.active
    }

    func snapshot() -> [String: PanelConversations] {
        bySurface
    }

    /// Fail-close any unacknowledged Codex launch boundary before scrape,
    /// suspension, or persistence can trust an owner from the prior process.
    ///
    /// A newer target runtime capture wins by timestamp. An exact explicit
    /// resume intent may preserve the same prior id. Plain or mismatched
    /// intent replaces every older owner with a real placeholder, matching
    /// the acknowledged `claim` path without permitting a late claim to
    /// regress the target that already started.
    @discardableResult
    func applyCodexLaunchBoundaries(
        _ markers: [CodexLaunchBoundaryMarker]
    ) -> [String] {
        var applied: [String] = []
        for marker in markers.sorted(by: {
            if $0.boundaryAt == $1.boundaryAt {
                return $0.surfaceId < $1.surfaceId
            }
            return $0.boundaryAt < $1.boundaryAt
        }) {
            let existing = bySurface[marker.surfaceId]?.active
            if let existing, existing.capturedAt >= marker.boundaryAt {
                continue
            }
            if let expectedResumeId = marker.expectedResumeId,
               let existing,
               existing.kind == "codex",
               !existing.placeholder,
               existing.id == expectedResumeId {
                continue
            }

            var payload: [String: PersistedJSONValue]? = nil
            if let existing, !existing.placeholder, !existing.id.isEmpty {
                payload = [
                    ConversationLifecyclePayloadKey.invalidatedConversationID: .string(existing.id)
                ]
            }
            let placeholder = ConversationRef(
                kind: "codex",
                id: "wrapper-claim:\(marker.surfaceId):durable-boundary",
                placeholder: true,
                cwd: existing?.cwd,
                capturedAt: marker.boundaryAt,
                capturedVia: .wrapperClaim,
                state: .unknown,
                diagnosticReason: "Codex launch boundary newer than durable owner",
                payload: payload
            )
            var conversations = bySurface[marker.surfaceId] ?? .empty
            conversations.active = placeholder
            bySurface[marker.surfaceId] = conversations
            applied.append(marker.surfaceId)
        }
        _ = auditGlobalOwnership()
        return applied
    }

    // MARK: - Bulk seed (used by snapshot restore)

    /// Replace the entire store contents in one shot. Called once on
    /// snapshot restore to seed from `SessionPanelSnapshot.surfaceConversations`.
    @discardableResult
    func seed(
        from records: [String: PanelConversations],
        permitsDeadProcessRecovery: @escaping @Sendable (String) -> Bool = { _ in true },
        permitsRecoveryCommit: (@Sendable (String) -> Bool)? = nil
    ) -> OwnershipAuditResult {
        authenticatedOpenCodeTuiPIDBySurface.removeAll()
        openCodeRouteGenerationBySurface.removeAll()
        openCodeRoutePendingBySurface.removeAll()
        openCodeBoundRouteIDBySurface.removeAll()
        self.permitsDeadProcessRecovery = permitsDeadProcessRecovery
        self.permitsRecoveryCommit = permitsRecoveryCommit
        openCodeMailboxAliasBySurface.removeAll()
        // Loading saved records is not an agent arriving in a panel.
        suppressIdentityMoves = true
        bySurface = records
        suppressIdentityMoves = false
        return auditGlobalOwnership()
    }

    // MARK: - Write

    /// Apply a wrapper launch boundary. Codex plain/mismatched launches
    /// invalidate prior exact ownership; exact Codex resume intent may
    /// preserve the same id while the target process starts. OpenCode stores
    /// an exact resumed ID as a reservation until that panel's TUI confirms
    /// its displayed root. Other kinds keep their existing wrapper rule.
    @discardableResult
    func claim(
        surfaceId: String,
        kind: String,
        cwd: String?,
        placeholderId: String,
        capturedAt: Date = Date(),
        diagnosticReason: String? = nil,
        expectedResumeId: String? = nil,
        interactivePID: Int32? = nil,
        openCodeRecoveryPayload: [String: PersistedJSONValue]? = nil
    ) -> ConversationRef {
        switch claim(
            surfaceId: surfaceId,
            kind: kind,
            cwd: cwd,
            placeholderId: placeholderId,
            capturedAt: capturedAt,
            diagnosticReason: diagnosticReason,
            expectedResumeId: expectedResumeId,
            interactivePID: interactivePID,
            openCodeRecoveryPayload: openCodeRecoveryPayload,
            expiresAt: nil
        ) {
        case .accepted(let ref):
            return ref
        case .expired:
            // `nil` never expires; retain an exhaustive fallback so the
            // legacy return shape stays total if the implementation changes.
            return bySurface[surfaceId]?.active ?? ConversationRef(
                kind: kind,
                id: placeholderId,
                placeholder: true,
                cwd: cwd,
                capturedAt: capturedAt,
                capturedVia: .wrapperClaim,
                state: .unknown,
                diagnosticReason: diagnosticReason ?? "wrapper-claim placeholder"
            )
        }
    }

    /// Expiring wrapper claim used by the launch handshake. Expiry is checked
    /// inside the actor immediately before mutation; a request that timed out
    /// in the wrapper cannot land later after the real Codex process starts.
    @discardableResult
    func claim(
        surfaceId: String,
        kind: String,
        cwd: String?,
        placeholderId: String,
        capturedAt: Date = Date(),
        diagnosticReason: String? = nil,
        expectedResumeId: String? = nil,
        interactivePID: Int32? = nil,
        openCodeRecoveryPayload: [String: PersistedJSONValue]? = nil,
        expiresAt: Date?
    ) -> ConversationClaimResult {
        if let expiresAt, expiresAt <= Date() {
            return .expired
        }

        authenticatedOpenCodeTuiPIDBySurface.removeValue(forKey: surfaceId)
        openCodeRouteGenerationBySurface.removeValue(forKey: surfaceId)
        openCodeRoutePendingBySurface.remove(surfaceId)
        openCodeBoundRouteIDBySurface.removeValue(forKey: surfaceId)
        openCodeMailboxAliasBySurface.removeValue(forKey: surfaceId)
        if kind == "opencode" {
            if let interactivePID, interactivePID > 0 {
                authenticatedOpenCodeTuiPIDBySurface[surfaceId] = interactivePID
                openCodeRouteGenerationBySurface[surfaceId] = 0
                openCodeRoutePendingBySurface.insert(surfaceId)
            }
        }

        let existing = bySurface[surfaceId]?.active

        var payload: [String: PersistedJSONValue]? = nil
        if kind == "codex" {
            // An exact `codex resume <uuid>` argv is lifecycle intent, not new
            // causal identity. Preserve only an exact match. Plain launches
            // and mismatched manual resumes atomically replace the old
            // lifecycle with a placeholder until runtimeEnv or safe scrape
            // evidence identifies it.
            if let expectedResumeId,
               let existing,
               existing.kind == kind,
               !existing.placeholder,
               existing.id == expectedResumeId {
                return .accepted(existing)
            }

            if let existing,
               existing.kind == kind,
               !existing.placeholder,
               !existing.id.isEmpty {
                payload = [
                    ConversationLifecyclePayloadKey.invalidatedConversationID: .string(existing.id)
                ]
            } else if case .string(let invalidatedId)? = existing?.payload?[
                ConversationLifecyclePayloadKey.invalidatedConversationID
            ] {
                payload = [
                    ConversationLifecyclePayloadKey.invalidatedConversationID: .string(invalidatedId)
                ]
            }
        } else if kind == "opencode" {
            if let expectedResumeId,
               let existing,
               existing.kind == kind,
               !existing.placeholder,
               existing.id == expectedResumeId {
                let refreshed = openCodeTuiClaim(
                    existing,
                    interactivePID: interactivePID,
                    recoveryPayload: openCodeRecoveryPayload
                )
                var snap = bySurface[surfaceId] ?? .empty
                snap.active = refreshed
                bySurface[surfaceId] = snap
                return .accepted(refreshed)
            }
            if let existing,
               existing.kind == kind,
               existing.placeholder,
               expectedOpenCodeResumeID(in: existing) == expectedResumeId,
               existing.capturedAt >= capturedAt {
                let refreshed = openCodeTuiClaim(
                    existing,
                    interactivePID: interactivePID,
                    recoveryPayload: openCodeRecoveryPayload
                )
                var snap = bySurface[surfaceId] ?? .empty
                snap.active = refreshed
                bySurface[surfaceId] = snap
                return .accepted(refreshed)
            }
            if let existing, existing.kind == kind, !existing.placeholder, !existing.id.isEmpty {
                payload = [ConversationLifecyclePayloadKey.invalidatedConversationID: .string(existing.id)]
            }
            if let expectedResumeId, let expiresAt,
               displayedOpenCodeOwners(for: expectedResumeId, excluding: surfaceId).isEmpty {
                payload = (payload ?? [:]).merging([
                    ConversationLifecyclePayloadKey.expectedResumeID: .string(expectedResumeId),
                    ConversationLifecyclePayloadKey.resumeExpiresAtEpochMs: .number(
                        (expiresAt.timeIntervalSince1970 * 1_000).rounded(.down)
                    )
                ]) { _, new in new }
            }
            if let interactivePID, interactivePID > 0 {
                payload = (payload ?? [:]).merging([
                    ConversationLifecyclePayloadKey.openCodeTuiPID: .number(Double(interactivePID))
                ]) { _, new in new }
            }
            if let openCodeRecoveryPayload, let interactivePID, interactivePID > 0 {
                payload = (payload ?? [:]).merging(openCodeRecoveryPayload) { _, new in new }
            }
        } else if let existing, existing.capturedVia != .wrapperClaim {
            // Claude's wrapper claim is intentionally backgrounded; its
            // SessionStart hook can win the race and land first. Retain all
            // exact non-wrapper evidence so a delayed claim cannot regress it.
            return .accepted(existing)
        }

        let claim = ConversationRef(
            kind: kind,
            id: placeholderId,
            placeholder: true,
            cwd: cwd,
            capturedAt: capturedAt,
            capturedVia: .wrapperClaim,
            state: .unknown,
            diagnosticReason: diagnosticReason ?? "wrapper-claim placeholder",
            payload: payload
        )

        if let existing, existing.capturedVia == .wrapperClaim {
            // Duplicate delivery of the same launch boundary is idempotent;
            // a later boundary refreshes the placeholder/activity floor.
            if existing.capturedAt >= capturedAt {
                return .accepted(existing)
            }
        }
        var snap = bySurface[surfaceId] ?? .empty
        snap.active = claim
        bySurface[surfaceId] = snap
        return .accepted(claim)
    }

    /// Apply a generic hook, scrape, or manual push. Runtime-environment
    /// capture and wrapper claims are reserved to their dedicated mutation
    /// seams and return `nil` without touching the store.
    ///
    /// Causal hooks are sticky against inferred sources. State defaults to
    /// `.alive`; callers pass `.tombstoned` or other states explicitly when
    /// warranted.
    @discardableResult
    func push(
        surfaceId: String,
        kind: String,
        id: String,
        source: CaptureSource,
        cwd: String? = nil,
        capturedAt: Date = Date(),
        state: ConversationState = .alive,
        diagnosticReason: String? = nil,
        payload: [String: PersistedJSONValue]? = nil,
        sessionEnded: Bool = false,
        transcriptPath: String? = nil,
        agentRun: String? = nil,
        sameAgentProcess: Bool = false
    ) -> ConversationRef? {
        guard source == .hook || source == .scrape || source == .manual else {
            return nil
        }
        guard payload?.keys.allSatisfy({ !ConversationLifecyclePayloadKey.genericPushReservedKeys.contains($0) }) ?? true else {
            return nil
        }
        if let current = bySurface[surfaceId]?.active,
           current.kind == "opencode",
           (current.payload?[ConversationLifecyclePayloadKey.openCodeTuiPID] != nil
                || current.payload?[ConversationLifecyclePayloadKey.openCodeRecoveryContextVersion] != nil) {
            // OpenCode v2 routes are mutated only through the authenticated
            // displayed-root/unbound-route or wrapper-claim seams. A generic
            // push of any kind can neither replace the route nor erase its
            // ownership marker.
            return nil
        }
        if sessionEnded, source == .hook, let current = bySurface[surfaceId]?.active {
            // An old hook cannot end the next conversation. Keep the exact
            // wrapper/hook identity and cwd instead of replacing them with a
            // generic unknown ref after the process has disappeared.
            guard current.kind == kind, current.id == id else { return current }
            guard current.state == .alive || current.state == .suspended
                || (current.state == .unknown && current.sessionEndedAt != nil) else { return current }
            var ended = current
            if current.state == .alive || current.state == .suspended {
                ended.sessionEndedAt = capturedAt
            }
            ended.state = .unknown
            // This ends the captured invocation; it does not capture a new
            // one. Retain its lower time bound to exclude older journal ends.
            ended.diagnosticReason = diagnosticReason
            var snapshot = bySurface[surfaceId] ?? .empty
            snapshot.active = ended
            bySurface[surfaceId] = snapshot
            return ended
        }
        var ref = ConversationRef(
            kind: kind,
            id: id,
            placeholder: false,
            cwd: cwd,
            capturedAt: capturedAt,
            capturedVia: source,
            state: state,
            diagnosticReason: diagnosticReason,
            payload: payload
        )
        ref.transcriptPath = ClaudeCodeStrategy.acceptedTranscriptPath(transcriptPath, kind: kind, id: id)
        ref.agentRun = agentRun
        if let known = bySurface[surfaceId]?.active, known.isSameConversation(as: ref) {
            ref.inheritFixedFacts(from: known)
        } else if agentRun == nil, source.isCausal, state == .alive,
                  let known = bySurface[surfaceId]?.active, !known.placeholder, known.kind == kind,
                  Self.agentRunIsAlive(known.agentRun) {
            // C11-586: a report that names no process, while the panel's
            // agent of this kind is running: it is that agent.
            ref.agentRun = known.agentRun
        } else if sameAgentProcess, source.isCausal, state == .alive,
                  var snapshot = bySurface[surfaceId], var known = snapshot.active,
                  !known.placeholder, known.kind == kind,
                  known.agentRun == nil || agentRun == nil {
            // C11-586: the agent itself says this is the process already
            // running here with a new conversation (Claude's `clear`). Both
            // refs carry one token, so the panel's mailbox identity stays.
            // Two different named processes are two agents whatever the
            // report says: the panel's ref is then a stale one.
            let run = known.agentRun ?? agentRun ?? "same-process:\(UUID().uuidString)"
            if known.agentRun != run {
                known.agentRun = run
                snapshot.active = known
                bySurface[surfaceId] = snapshot
            }
            ref.agentRun = run
        }
        _ = reconcile(surfaceId: surfaceId, candidate: ref)
        _ = auditGlobalOwnership()
        if source.isCausal, state == .alive { noteLiveReport(surfaceId: surfaceId, kind: kind, id: id) }
        return bySurface[surfaceId]?.active ?? ref
    }

    /// Recheck on the actor before transcript verification. A late end hook,
    /// clear or replacement cannot be overwritten by the child-exit cache read.
    func prepareOutsideSignalRecovery(surfaceId: UUID, expected: ConversationRef, evidence: HCEndEvidence,
                                      journal: JournalSnapshot?) -> ConversationRef? {
        guard let current = bySurface[surfaceId.uuidString]?.active,
              current.id == expected.id, current.kind == expected.kind else { return nil }
        guard let ref = HCOutsideSignalConversation.resolve(panelID: surfaceId, evidence: evidence,
            conversation: current, journal: journal) else { return nil }
        var snapshot = bySurface[surfaceId.uuidString] ?? .empty
        snapshot.active = ref
        bySurface[surfaceId.uuidString] = snapshot
        return ref
    }

    /// The native stream already verified the SessionStart hook's ancestry and
    /// process birth. Check its current registration inside this actor mutation
    /// so deferred work from an older /clear hook cannot displace the new owner.
    /// This captures identity only; offline journal phase remains historical
    /// until a genuine live hook reports it.
    ///
    /// C11H-196: `cwd` is the agent process's own working directory, read
    /// from the verified peer. A resume needs it (Claude files a transcript
    /// under its start folder), and an existing ref of the same session keeps
    /// its cwd when the process's cannot be read.
    @discardableResult
    func captureClaudeBridgeSession(surfaceId: String, sessionID: String, cwd: String? = nil,
                                    isCurrent: @Sendable () -> Bool) -> ConversationRef? {
        guard UUID(uuidString: surfaceId) != nil, UUID(uuidString: sessionID) != nil, isCurrent() else { return nil }
        let existing = bySurface[surfaceId]?.active
        let sameSession = existing.map { $0.kind == "claude-code" && $0.id.lowercased() == sessionID.lowercased() } ?? false
        let knownCwd = cwd.flatMap { $0.isEmpty ? nil : $0 } ?? (sameSession ? existing?.cwd : nil)
        if let existing, sameSession, existing.isEligibleCausalOwner {
            guard existing.cwd == nil, let knownCwd else { return existing }
            var filled = existing
            filled.cwd = knownCwd
            var snapshot = bySurface[surfaceId] ?? .empty
            snapshot.active = filled
            bySurface[surfaceId] = snapshot
            return filled
        }
        var ref = ConversationRef(kind: "claude-code", id: sessionID, placeholder: false, cwd: knownCwd,
                                  capturedAt: Date(), capturedVia: .hook, state: .alive,
                                  diagnosticReason: "exact session recovered from its live SessionStart bridge")
        if let existing, sameSession {
            ref.inheritFixedFacts(from: existing)
        } else if let existing, !existing.placeholder, existing.kind == "claude-code",
                  Self.agentRunIsAlive(existing.agentRun) {
            // C11-586: the panel's Claude is running and its bridge names
            // another session: the same agent, after a cleared context.
            ref.agentRun = existing.agentRun
        }
        var snapshot = bySurface[surfaceId] ?? .empty
        snapshot.active = ref
        bySurface[surfaceId] = snapshot
        _ = auditGlobalOwnership()
        noteLiveReport(surfaceId: surfaceId, kind: "claude-code", id: sessionID)
        return bySurface[surfaceId]?.active
    }

    enum HookSessionAdoption: Equatable, Sendable {
        case adopted
        /// A real ref holds the panel. Later hooks of this session cannot change that.
        case refusedByRealRef
        /// The hook was observed before the panel's newest wrapper claim: it
        /// belongs to an earlier launch.
        case staleObservation
    }

    /// A later hook recovering the session id a lost SessionStart would have
    /// pushed (C11-580). Fills only an empty slot or this kind's wrapper
    /// placeholder, and only with an observation no older than that
    /// placeholder; a real ref of any source stays.
    @discardableResult
    func adoptHookSession(surfaceId: String, kind: String, id: String, observedAtMs: Int64) -> HookSessionAdoption {
        let current = bySurface[surfaceId]?.active
        if let current {
            guard current.placeholder, current.capturedVia == .wrapperClaim, current.kind == kind else {
                return .refusedByRealRef
            }
            // Millisecond grain on both sides: the hook's clock is a whole ms.
            let claimedAtMs = Int64((current.capturedAt.timeIntervalSince1970 * 1_000).rounded(.down))
            guard observedAtMs >= claimedAtMs else { return .staleObservation }
        }
        _ = push(surfaceId: surfaceId, kind: kind, id: id, source: .hook, cwd: current?.cwd)
        return .adopted
    }

    /// Capture the root displayed by one OpenCode TUI. The check and write
    /// are one actor mutation: another panel's exact ref or pre-capture
    /// `-s` reservation rejects the candidate without changing ownership.
    @discardableResult
    func captureDisplayedOpenCodeRoot(
        surfaceId: String,
        id: String,
        cwd: String?,
        callerPID: Int32?,
        routeGeneration: Int64? = nil,
        capturedAt: Date = Date()
    ) -> DisplayedOpenCodeCaptureResult {
        guard let callerPID, callerPID > 0,
              authenticatedOpenCodeTuiPIDBySurface[surfaceId] == callerPID,
              let current = bySurface[surfaceId]?.active,
              expectedOpenCodeTuiPID(in: current) == callerPID else {
            return .unauthorized
        }
        let requestedGeneration = routeGeneration ?? ((openCodeRouteGenerationBySurface[surfaceId] ?? 0) + 1)
        guard advanceOpenCodeRouteGeneration(
            surfaceId: surfaceId,
            routeGeneration: requestedGeneration,
            rootID: id
        ) else {
            return .staleRouteGeneration
        }
        let owners = displayedOpenCodeOwners(for: id, excluding: surfaceId)
        if !owners.isEmpty {
            var snap = bySurface[surfaceId] ?? .empty
            if var existing = snap.active {
                existing.state = .unknown
                existing.diagnosticReason = "OpenCode displayed route \(id) conflicts with a session owned by panel(s): \(owners.joined(separator: ","))"
                snap.active = existing
            } else {
                snap.active = ConversationRef(
                    kind: "opencode",
                    id: "wrapper-claim:\(surfaceId):displayed-route-conflict",
                    placeholder: true,
                    cwd: cwd,
                    capturedAt: capturedAt,
                    capturedVia: .wrapperClaim,
                    state: .unknown,
                    diagnosticReason: "OpenCode displayed route \(id) conflicts with panel(s): \(owners.joined(separator: ",")), TUI PID \(callerPID)",
                    payload: current.payload
                )
            }
            openCodeRoutePendingBySurface.insert(surfaceId)
            openCodeBoundRouteIDBySurface.removeValue(forKey: surfaceId)
            openCodeMailboxAliasBySurface.removeValue(forKey: surfaceId)
            if owners.count == 1, let ownerID = UUID(uuidString: owners[0]) {
                openCodeMailboxAliasBySurface[surfaceId] = OpenCodeMailboxAlias(sessionID: id, ownerPanelID: ownerID)
            }
            bySurface[surfaceId] = snap
            return .conflict(ownerSurfaceIds: owners, preservedRef: snap.active)
        }

        var payload = current.payload ?? [:]
        payload.removeValue(forKey: ConversationLifecyclePayloadKey.expectedResumeID)
        payload.removeValue(forKey: ConversationLifecyclePayloadKey.resumeExpiresAtEpochMs)
        let ref = ConversationRef(
            kind: "opencode",
            id: id,
            placeholder: false,
            cwd: cwd,
            capturedAt: capturedAt,
            capturedVia: .hook,
            state: .alive,
            diagnosticReason: "displayed root captured by this OpenCode TUI",
            payload: payload.isEmpty ? nil : payload
        )
        var snap = bySurface[surfaceId] ?? .empty
        snap.active = ref
        openCodeRoutePendingBySurface.remove(surfaceId)
        openCodeMailboxAliasBySurface.removeValue(forKey: surfaceId)
        openCodeBoundRouteIDBySurface[surfaceId] = id
        bySurface[surfaceId] = snap
        _ = auditGlobalOwnership()
        noteLiveReport(surfaceId: surfaceId, kind: "opencode", id: id)
        return .accepted(bySurface[surfaceId]?.active ?? ref)
    }

    /// Mark a route as pending or child before it can receive typed fallback.
    /// Exact ownership is removed unless the requested route is already the
    /// same exact root or the wrapper has reserved this exact resume ID.
    @discardableResult
    func markDisplayedOpenCodeRouteUnbound(
        surfaceId: String,
        id: String,
        cwd: String?,
        routeState: String,
        callerPID: Int32?,
        routeGeneration: Int64? = nil,
        capturedAt: Date = Date()
    ) -> OpenCodeUnboundRouteResult {
        guard (["pending", "child", "no-route"].contains(routeState)),
              isValidOpencodeSessionId(id),
              let callerPID, callerPID > 0,
              authenticatedOpenCodeTuiPIDBySurface[surfaceId] == callerPID,
              let current = bySurface[surfaceId]?.active,
              expectedOpenCodeTuiPID(in: current) == callerPID else {
            return .unauthorized
        }
        let requestedGeneration = routeGeneration ?? ((openCodeRouteGenerationBySurface[surfaceId] ?? 0) + 1)
        guard advanceOpenCodeRouteGeneration(
            surfaceId: surfaceId,
            routeGeneration: requestedGeneration,
            rootID: nil
        ) else {
            return .staleRouteGeneration
        }
        if routeState == "pending", !current.placeholder, current.id == id {
            return .accepted(current)
        }
        let reservedID = expectedOpenCodeResumeID(in: current)
        if routeState == "pending", reservedID == id {
            return .accepted(current)
        }

        var payload = current.payload ?? [:]
        payload.removeValue(forKey: ConversationLifecyclePayloadKey.expectedResumeID)
        payload.removeValue(forKey: ConversationLifecyclePayloadKey.resumeExpiresAtEpochMs)
        if !current.placeholder, !current.id.isEmpty {
            payload[ConversationLifecyclePayloadKey.invalidatedConversationID] = .string(current.id)
        }
        let detail: String
        switch routeState {
        case "child": detail = "is a child session"
        case "no-route": detail = "has no displayed session"
        default: detail = "is awaiting root verification"
        }
        let ref = ConversationRef(
            kind: "opencode",
            id: "wrapper-claim:\(surfaceId):unbound-route",
            placeholder: true,
            cwd: cwd ?? current.cwd,
            capturedAt: capturedAt,
            capturedVia: .hook,
            state: .unknown,
            diagnosticReason: "OpenCode displayed route \(id) \(detail); no root binding",
            payload: payload.isEmpty ? nil : payload
        )
        var snap = bySurface[surfaceId] ?? .empty
        snap.active = ref
        openCodeRoutePendingBySurface.insert(surfaceId)
        openCodeBoundRouteIDBySurface.removeValue(forKey: surfaceId)
        openCodeMailboxAliasBySurface.removeValue(forKey: surfaceId)
        bySurface[surfaceId] = snap
        _ = auditGlobalOwnership()
        return .accepted(bySurface[surfaceId]?.active ?? ref)
    }

    private func expectedOpenCodeResumeID(in ref: ConversationRef, now: Date = Date()) -> String? {
        guard ref.kind == "opencode", ref.placeholder,
              case .string(let expectedID)? = ref.payload?[ConversationLifecyclePayloadKey.expectedResumeID],
              case .number(let expiresAtMs)? = ref.payload?[ConversationLifecyclePayloadKey.resumeExpiresAtEpochMs],
              expiresAtMs.isFinite,
              expiresAtMs > now.timeIntervalSince1970 * 1_000 else {
            return nil
        }
        return expectedID
    }

    private func expectedOpenCodeTuiPID(in ref: ConversationRef) -> Int32? {
        guard ref.kind == "opencode",
              case .number(let raw)? = ref.payload?[ConversationLifecyclePayloadKey.openCodeTuiPID],
              raw.isFinite, raw > 0, raw <= Double(Int32.max), raw.rounded(.towardZero) == raw else {
            return nil
        }
        return Int32(raw)
    }

    /// A per-claim generation fences late route writes after the TUI has
    /// advanced. The lock-backed cache is advanced at socket receipt, before
    /// the actor mutation can queue, so an older queued write cannot land in
    /// the gap before the newer actor call begins.
    private func advanceOpenCodeRouteGeneration(
        surfaceId: String,
        routeGeneration: Int64,
        rootID: String?
    ) -> Bool {
        guard routeGeneration > 0 else { return false }
        let currentGeneration = openCodeRouteGenerationBySurface[surfaceId] ?? 0
        let cachedGeneration = ConversationStorePanelRefCache.shared.latestRouteGeneration(surfaceId: surfaceId)
        guard routeGeneration >= currentGeneration, routeGeneration >= cachedGeneration else { return false }

        if routeGeneration > currentGeneration {
            openCodeRouteGenerationBySurface[surfaceId] = routeGeneration
            openCodeRoutePendingBySurface.insert(surfaceId)
            openCodeBoundRouteIDBySurface.removeValue(forKey: surfaceId)
            openCodeMailboxAliasBySurface.removeValue(forKey: surfaceId)
            return true
        }
        if openCodeRoutePendingBySurface.contains(surfaceId) { return true }
        guard let rootID else { return false }
        return openCodeBoundRouteIDBySurface[surfaceId] == rootID
    }

    private func openCodeTuiClaim(
        _ ref: ConversationRef,
        interactivePID: Int32?,
        recoveryPayload: [String: PersistedJSONValue]?
    ) -> ConversationRef {
        guard let interactivePID, interactivePID > 0 else { return ref }
        var refreshed = ref
        var payload = ref.payload ?? [:]
        for key in [
            ConversationLifecyclePayloadKey.openCodeRecoveryContextVersion,
            ConversationLifecyclePayloadKey.openCodeRecoveryHome,
            ConversationLifecyclePayloadKey.openCodeRecoveryXDGDataHome,
            ConversationLifecyclePayloadKey.openCodeRecoveryDatabaseOverride,
        ] {
            payload.removeValue(forKey: key)
        }
        payload[ConversationLifecyclePayloadKey.openCodeTuiPID] = .number(Double(interactivePID))
        if let recoveryPayload {
            payload.merge(recoveryPayload) { _, new in new }
        }
        refreshed.payload = payload
        return refreshed
    }

    private func displayedOpenCodeOwners(for id: String, excluding surfaceId: String, now: Date = Date()) -> [String] {
        bySurface.compactMap { ownerSurfaceId, conversations in
            guard ownerSurfaceId != surfaceId,
                  let ref = conversations.active,
                  ref.kind == "opencode",
                  ref.state != .tombstoned,
                  ref.state != .unsupported else { return nil }
            guard isLiveOpenCodeTUIOwner(ref) else { return nil }
            if (!ref.placeholder && ref.id == id) || expectedOpenCodeResumeID(in: ref, now: now) == id {
                return ownerSurfaceId
            }
            return nil
        }.sorted()
    }

    /// A displayed v2 route owns its session only while the TUI process that
    /// authenticated the claim still exists. The start-time stamp distinguishes
    /// a dead TUI from a later process that reused its pid. Older persisted
    /// claims lack the stamp, so their pid must still exist to retain ownership.
    /// Legacy v1 captures have no pid marker and keep their prior ownership rule.
    private func isLiveOpenCodeTUIOwner(_ ref: ConversationRef) -> Bool {
        guard let rawPIDValue = ref.payload?[ConversationLifecyclePayloadKey.openCodeTuiPID] else {
            return true
        }
        guard case .number(let rawPID) = rawPIDValue,
              rawPID.isFinite, rawPID > 1, rawPID <= Double(Int32.max),
              rawPID.rounded(.towardZero) == rawPID else { return true }
        guard let process = MailboxAgentForeground.processTerminalInfo(pid: pid_t(rawPID)),
              !process.isZombie else { return false }
        if let rawStart = ref.payload?[ConversationLifecyclePayloadKey.openCodeTuiProcessStartTime] {
            guard case .number(let expectedStart) = rawStart,
                  expectedStart.isFinite, expectedStart > 0,
                  expectedStart < Double(UInt64.max),
                  expectedStart.rounded(.towardZero) == expectedStart else { return true }
            return process.startTime == UInt64(expectedStart)
        }
        return true
    }

    /// Apply exact identity read by the target Codex subprocess. This is a
    /// separate mutation seam because causal lifecycle changes must not be
    /// subjected to inferred timestamp tiebreaking.
    @discardableResult
    func captureRuntimeEnv(
        surfaceId: String,
        id: String,
        cwd: String?,
        capturedAt: Date = Date()
    ) -> RuntimeEnvCaptureResult {
        let existing = bySurface[surfaceId]?.active
        // A same-id report on a ref that is not `.alive` is the live agent
        // proving its identity again; it heals rather than no-ops.
        let isIdempotent = existing?.kind == "codex"
            && existing?.id == id
            && existing?.capturedVia == .runtimeEnv
            && existing?.quarantineReason == nil
            && existing?.state == .alive

        if isIdempotent, let existing {
            noteLiveReport(surfaceId: surfaceId, kind: "codex", id: id)
            return RuntimeEnvCaptureResult(
                outcome: .idempotent,
                ref: existing,
                affectedSurfaceIds: []
            )
        }

        let ref = ConversationRef(
            kind: "codex",
            id: id,
            placeholder: false,
            cwd: cwd,
            capturedAt: capturedAt,
            capturedVia: .runtimeEnv,
            state: .alive,
            diagnosticReason: "exact id captured from target runtime environment"
        )
        var snap = bySurface[surfaceId] ?? .empty
        // A new runtime id on this same live surface is a new causal lifecycle
        // event. Replace the prior active id before the global ownership audit;
        // the audit will quarantine conflicts rather than timestamp-winning.
        snap.active = ref
        bySurface[surfaceId] = snap

        let audit = auditGlobalOwnership()
        noteLiveReport(surfaceId: surfaceId, kind: "codex", id: id)
        let stored = bySurface[surfaceId]?.active ?? ref
        return RuntimeEnvCaptureResult(
            outcome: stored.isQuarantined ? .quarantinedConflict : .accepted,
            ref: stored,
            affectedSurfaceIds: audit.quarantinedSurfaceIds
        )
    }

    /// Apply a scrape result. Same reconciliation rule as `push`. This is
    /// the canonical write entry for the live scrape-capture pipeline and the
    /// name downstream kinds (pi, omp) build against.
    @discardableResult
    func applyScrape(
        surfaceId: String,
        ref: ConversationRef
    ) -> ConversationRef {
        _ = reconcile(surfaceId: surfaceId, candidate: ref)
        _ = auditGlobalOwnership()
        return bySurface[surfaceId]?.active ?? ref
    }

    /// Live scrape-capture driver. Runs the pure `ScrapeCapturePipeline`
    /// against the current store contents (so claim-time / push filters see
    /// the seeded refs), then applies each scrape-derived ref under actor
    /// isolation. Returns what was applied, for diagnostics.
    ///
    /// This is the runtime call the architecture finding identified as
    /// missing: it is the single place that connects scrapers → strategies →
    /// store at restore, lighting up codex (and future pi/omp) resume.
    @discardableResult
    func runScrapeCapture(
        contexts: [ScrapeCaptureContext],
        pipeline: ScrapeCapturePipeline
    ) async throws -> ScrapeCaptureCommitResult {
        let batch = try await pipeline.collectCandidateBatch(contexts: contexts)
        return applyScrapeBatch(batch, pipeline: pipeline)
    }

    /// Commit a previously collected batch in one non-suspending actor turn.
    /// Runtime causal reports that landed while collection was in flight are
    /// read from current `bySurface` here and cannot be overwritten by a stale
    /// inferred proposal.
    @discardableResult
    func applyScrapeBatch(
        _ batch: ScrapeCandidateBatch,
        pipeline: ScrapeCapturePipeline,
        isStartupRecovery: Bool = false
    ) -> ScrapeCaptureCommitResult {
        var working = bySurface
        let plan = pipeline.reconcileBatch(batch, existing: working)
        var appliedSurfaceIds = Set<String>()

        for (surfaceId, reason) in plan.quarantineReasonsBySurface {
            guard !isStartupRecovery || commitsRecovery(surfaceId) else { continue }
            Self.quarantine(
                surfaceId: surfaceId,
                reason: reason,
                records: &working
            )
        }

        for (surfaceId, ref) in plan.refsBySurface {
            guard !isStartupRecovery || commitsRecovery(surfaceId) else { continue }
            var conversations = working[surfaceId] ?? .empty
            if let existing = conversations.active,
               !Self._testShouldReplace(existing: existing, candidate: ref) {
                continue
            }
            conversations.active = ref
            working[surfaceId] = conversations
            appliedSurfaceIds.insert(surfaceId)
        }

        let audit = Self.auditGlobalOwnership(records: &working)
        bySurface = working
        let applied = appliedSurfaceIds.sorted().compactMap { surfaceId in
            bySurface[surfaceId]?.active.map {
                AppliedConversationRef(surfaceId: surfaceId, ref: $0)
            }
        }
        let quarantined = Set(audit.quarantinedSurfaceIds)
            .union(plan.quarantineReasonsBySurface.keys)
            .sorted()
        return ScrapeCaptureCommitResult(
            applied: applied,
            quarantinedSurfaceIds: quarantined
        )
    }

    /// Mark the surface's active ref as tombstoned. Operator-initiated
    /// (`c11 conversation tombstone`) or strategy-confirmed (Claude with
    /// hook history + missing session file).
    func tombstone(
        surfaceId: String,
        reason: String?,
        at: Date = Date()
    ) {
        guard var snap = bySurface[surfaceId], var active = snap.active else { return }
        active.state = .tombstoned
        active.updateLifecycleTimestamp(at)
        active.diagnosticReason = reason ?? "tombstoned"
        snap.active = active
        bySurface[surfaceId] = snap
    }

    /// Bulk-suspend all alive refs. Called from `applicationWillTerminate`
    /// before the snapshot is written so resume on next launch is gated
    /// on `state = .suspended`.
    func suspendAllAlive(at: Date = Date()) {
        for (key, var snap) in bySurface {
            guard permitsDeadProcessRecovery(key) else { continue }
            if var active = snap.active, active.state == .alive {
                active.state = .suspended
                active.updateLifecycleTimestamp(at)
                snap.active = active
                bySurface[key] = snap
            }
        }
    }

    /// Bulk-transition all active refs to `.unknown`. Production uses it only
    /// for the `app restart --no-resume` policy, so the restarted layout's
    /// old conversations stay down on later launches too. A failed or slow
    /// audit never calls it: failure is reported, never written.
    func markAllUnknown(at: Date = Date(), reason: String = "crash recovery (dirty sentinel)") {
        for (key, var snap) in bySurface {
            guard permitsDeadProcessRecovery(key) else { continue }
            if var active = snap.active {
                active.state = .unknown
                active.updateLifecycleTimestamp(at)
                active.diagnosticReason = reason
                snap.active = active
                bySurface[key] = snap
            }
        }
    }

    /// Crash-recovery reclassification. Replaces the blanket `markAllUnknown`
    /// on the dirty-sentinel path: instead of forcing every ref to
    /// `.unknown` (which made `resume()` skip the very case it exists for),
    /// verify each resumable ref against on-disk evidence via its strategy.
    ///
    /// For each active ref currently `.alive` or `.suspended`:
    /// - strategy confirms the transcript on disk → `.suspended`
    ///   ("crash recovery: transcript verified on disk"), so the resume
    ///   strategy will type `claude … --resume <id>` on next restore.
    /// - strategy reports missing → `.unknown`
    ///   ("crash recovery: transcript not found").
    /// - strategy cannot verify → `.unknown`
    ///   ("crash recovery: transcript verification unavailable").
    ///
    /// Refs already `.unknown`, `.tombstoned`, or `.unsupported` are left
    /// untouched. This preserves the `/exit`-no-resume contract (a SessionEnd
    /// tombstone stays a tombstone) and keeps unsupported kinds resumable by
    /// a future binary.
    ///
    /// Verification routes through the strategy seam
    /// (`ConversationStrategy.transcriptExists`) so other TUI kinds can add
    /// their own checks later. The filesystem is injectable for tests;
    /// production passes `DefaultConversationFilesystem`. Stat only — never
    /// opens transcript bytes. `surfaceIds` limits the pass to those
    /// surfaces (refs a late scrape just applied).
    func reclassifyAfterCrash(
        registry: ConversationStrategyRegistry,
        filesystem: ConversationFilesystem = DefaultConversationFilesystem(),
        at: Date = Date(),
        surfaceIds: Set<String>? = nil
    ) {
        applyCrashTranscriptVerdicts(
            Self.crashTranscriptVerdicts(
                for: bySurface,
                registry: registry,
                filesystem: filesystem,
                surfaceIds: surfaceIds
            ),
            at: at
        )
    }

    /// The disk half of `reclassifyAfterCrash`, pure and nonisolated so
    /// startup stats transcripts off the actor (a Codex check walks
    /// `~/.codex/sessions`) while socket calls keep reaching the store.
    nonisolated static func crashTranscriptVerdicts(
        for records: [String: PanelConversations],
        registry: ConversationStrategyRegistry,
        filesystem: ConversationFilesystem,
        surfaceIds: Set<String>? = nil
    ) -> [String: CrashTranscriptVerdict] {
        var verdicts: [String: CrashTranscriptVerdict] = [:]
        for (key, conversations) in records {
            if let surfaceIds, !surfaceIds.contains(key) { continue }
            guard let active = conversations.active,
                  active.state == .alive || active.state == .suspended else { continue }
            let strategy = registry.strategy(forKind: active.kind)
            let exists = strategy?.transcriptExists(for: active, filesystem: filesystem)
            verdicts[key] = CrashTranscriptVerdict(
                id: active.id,
                exists: exists,
                expectedRef: active,
                recoveredCwd: exists == true ? strategy?.recoveredCwd(for: active, filesystem: filesystem) : nil,
                lastActivity: exists == true ? strategy?.transcriptModifiedAt(for: active, filesystem: filesystem) : nil
            )
        }
        return verdicts
    }

    /// Commit verdicts in one actor turn. A ref that changed while they were
    /// computed (another id, or no longer `.alive`/`.suspended`) keeps its
    /// newer state.
    ///
    /// C11H-196: `downgradeUnverifiable: false` (a host end after a clean
    /// shutdown) leaves a ref that cannot be checked as it was, instead of
    /// marking it unknown. A verified ref takes the transcript's recovered cwd.
    func applyCrashTranscriptVerdicts(
        _ verdicts: [String: CrashTranscriptVerdict],
        at: Date = Date(),
        downgradeUnverifiable: Bool = true
    ) {
        for (key, verdict) in verdicts {
            guard commitsRecovery(key) else { continue }
            guard var snap = bySurface[key], var active = snap.active,
                  active == verdict.expectedRef,
                  active.state == .alive || active.state == .suspended else { continue }
            switch verdict.exists {
            case .some(true):
                active.state = .suspended
                active.diagnosticReason = "crash recovery: transcript verified on disk"
                if let cwd = verdict.recoveredCwd, !cwd.isEmpty { active.cwd = cwd }
            case .some(false):
                active.state = .unknown
                active.diagnosticReason = "crash recovery: transcript not found"
            case .none:
                guard downgradeUnverifiable else { continue }
                active.state = .unknown
                active.diagnosticReason = "crash recovery: transcript verification unavailable"
            }
            active.updateLifecycleTimestamp(at)
            snap.active = active
            bySurface[key] = snap
        }
    }

    /// C11H-196: the operator asked to resume this panel's saved conversation
    /// after a host end. It becomes the panel's active ref again (a session
    /// started there meanwhile no longer is), resumable by the operator's say.
    /// Returns the ref as stored after the ownership audit.
    func restoreForOperatorResume(surfaceId: String, ref: ConversationRef) -> ConversationRef? {
        var restored = ref
        if restored.state != .alive, restored.state != .suspended { restored.state = .suspended }
        restored.diagnosticReason = "operator resume after host end"
        // C11-586: the process that ran it is gone; the resume starts another.
        restored.agentRun = nil
        // The saved copy may predate what the store learned since.
        if let current = bySurface[surfaceId]?.active, current.isSameConversation(as: restored),
           restored.transcriptPath == nil {
            restored.transcriptPath = current.transcriptPath
        }
        var snapshot = bySurface[surfaceId] ?? .empty
        snapshot.active = restored
        bySurface[surfaceId] = snapshot
        _ = auditGlobalOwnership()
        return bySurface[surfaceId]?.active
    }

    /// Wipe a surface's conversations. Operator escape hatch
    /// (`c11 conversation clear`).
    func clear(surfaceId: String) {
        authenticatedOpenCodeTuiPIDBySurface.removeValue(forKey: surfaceId)
        openCodeRouteGenerationBySurface.removeValue(forKey: surfaceId)
        openCodeRoutePendingBySurface.remove(surfaceId)
        openCodeBoundRouteIDBySurface.removeValue(forKey: surfaceId)
        openCodeMailboxAliasBySurface.removeValue(forKey: surfaceId)
        bySurface.removeValue(forKey: surfaceId)
    }

    /// Process-wide ownership audit. Called after snapshot seed and every
    /// exact-id mutation; no observer can see a newly duplicated resumable id
    /// or a noncausal Codex owner in a repeated normalized cwd.
    @discardableResult
    func auditGlobalOwnership() -> OwnershipAuditResult {
        Self.auditGlobalOwnership(records: &bySurface)
    }

    // MARK: - Reconciliation

    /// Apply the reconciliation rule. Returns the chosen winner (`nil` if
    /// the candidate lost outright). The store always contains the winner
    /// after this call; the return value is the same ref the caller passed
    /// in iff the candidate won.
    @discardableResult
    private func reconcile(
        surfaceId: String,
        candidate: ConversationRef
    ) -> ConversationRef? {
        var snap = bySurface[surfaceId] ?? .empty
        guard let existing = snap.active else {
            snap.active = candidate
            bySurface[surfaceId] = snap
            return candidate
        }
        if shouldReplace(existing: existing, candidate: candidate) {
            snap.active = candidate
            bySurface[surfaceId] = snap
            return candidate
        }
        return nil
    }

    private static func auditGlobalOwnership(
        records: inout [String: PanelConversations]
    ) -> OwnershipAuditResult {
        var grouped: [ConversationIdentity: [(surfaceId: String, ref: ConversationRef)]] = [:]
        for (surfaceId, conversations) in records {
            guard let ref = conversations.active,
                  !ref.placeholder,
                  !ref.id.isEmpty,
                  ref.state != .tombstoned,
                  ref.state != .unsupported else { continue }
            grouped[ConversationIdentity(kind: ref.kind, id: ref.id), default: []]
                .append((surfaceId, ref))
        }

        var affected = Set<String>()
        for entries in grouped.values where entries.count > 1 {
            let causal = entries.filter { $0.ref.hasCausalExactEvidence }
            if causal.count == 1, let causalSurface = causal.first?.surfaceId {
                for entry in entries where entry.surfaceId != causalSurface {
                    quarantine(
                        surfaceId: entry.surfaceId,
                        reason: .displacedByCausalOwner,
                        records: &records
                    )
                    affected.insert(entry.surfaceId)
                }
            } else {
                let reason: ConversationQuarantineReason = causal.count > 1
                    ? .conflictingCausalIdentity
                    : .duplicateInferredIdentity
                for entry in entries {
                    quarantine(
                        surfaceId: entry.surfaceId,
                        reason: reason,
                        records: &records
                    )
                    affected.insert(entry.surfaceId)
                }
            }
        }

        // Same cwd is exclusion-only for inferred Codex ownership. Run this
        // from the Store rather than only from typed scrape contexts: snapshot
        // seeding intentionally accepts persisted refs from terminal panels
        // whose terminal_type metadata is missing or empty.
        let codexCwdGroups = Dictionary(
            grouping: records.compactMap {
                (surfaceId, conversations) -> (
                    cwd: String,
                    surfaceId: String,
                    ref: ConversationRef
                )? in
                guard let ref = conversations.active,
                      ref.kind == "codex",
                      ref.state != .tombstoned,
                      ref.state != .unsupported,
                      let cwd = normalizedCodexOwnershipCwd(ref.cwd) else {
                    return nil
                }
                return (cwd, surfaceId, ref)
            },
            by: { $0.cwd }
        )
        for entries in codexCwdGroups.values where entries.count > 1 {
            for entry in entries
                where !entry.ref.isEligibleCausalOwner
                    && entry.ref.quarantineReason == nil {
                quarantine(
                    surfaceId: entry.surfaceId,
                    reason: .sameCwdWithoutCausalIdentity,
                    records: &records
                )
                affected.insert(entry.surfaceId)
            }
        }
        return OwnershipAuditResult(quarantinedSurfaceIds: affected.sorted())
    }

    private static func normalizedCodexOwnershipCwd(_ cwd: String?) -> String? {
        guard let cwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cwd.isEmpty else { return nil }
        return URL(fileURLWithPath: cwd).standardizedFileURL.path
    }

    private static func quarantine(
        surfaceId: String,
        reason: ConversationQuarantineReason,
        records: inout [String: PanelConversations]
    ) {
        var conversations = records[surfaceId] ?? .empty
        var ref = conversations.active ?? ConversationRef(
            kind: "codex",
            id: "quarantine:\(surfaceId)",
            placeholder: true,
            capturedVia: .wrapperClaim,
            state: .unknown
        )
        ref.state = .unknown
        ref.quarantineReason = reason
        ref.diagnosticReason = "quarantined:\(reason.rawValue)"
        conversations.active = ref
        records[surfaceId] = conversations
    }

    /// The reconciliation rule. Evidence strength wins first. Within one
    /// tier, latest `capturedAt` wins; source priority breaks close ties.
    /// Wrapper-claim remains conservative and never displaces stronger
    /// evidence regardless of timestamp.
    ///
    /// C11-24 review (M2): single source of truth. The actor calls
    /// through to the nonisolated static so the rule cannot drift between
    /// the production path and the test predicate.
    private static let closeTimeWindow: TimeInterval = 0.5

    func shouldReplace(existing: ConversationRef, candidate: ConversationRef) -> Bool {
        return Self._testShouldReplace(existing: existing, candidate: candidate)
    }
}

extension ConversationStore {
    /// Synchronous reconciliation predicate. Reused by the actor's
    /// `shouldReplace` and exposed for state-machine unit tests so
    /// neither side has to construct an actor or duplicate the rule.
    static func _testShouldReplace(
        existing: ConversationRef,
        candidate: ConversationRef
    ) -> Bool {
        // Evidence strength is sticky across time. A scrape/manual write can
        // never displace a causal runtime/hook ref, and causal evidence always
        // replaces an inferred or placeholder ref on the same surface.
        if candidate.capturedVia.evidenceTier != existing.capturedVia.evidenceTier {
            return candidate.capturedVia.evidenceTier > existing.capturedVia.evidenceTier
        }
        // Wrapper-claim never replaces non-wrapperClaim sources.
        if candidate.capturedVia == .wrapperClaim, existing.capturedVia != .wrapperClaim {
            return false
        }
        let dt = candidate.capturedAt.timeIntervalSince(existing.capturedAt)
        if dt > closeTimeWindow {
            return true
        }
        if dt < -closeTimeWindow {
            return false
        }
        // Within the close-time window: source priority wins.
        return candidate.capturedVia.priority > existing.capturedVia.priority
    }
}

// MARK: - Mailbox identity follows the agent (C11-586)

/// What a change of a panel's active conversation means for the mailbox
/// identity on that panel. `mailbox.address` and the keys beside it are set
/// by an agent, so they belong to that agent. Left on the panel, they hand
/// its mail to whichever agent starts there next.
///
/// The question is whether the agent changed, not whether the conversation
/// id did: an agent that clears its context is the same seat and keeps its
/// mail.
enum MailboxIdentityTransition: Equatable, Sendable {
    case none
    /// Another agent process took the panel. The keys the previous agent set
    /// are held with its conversation, and the new agent sets its own.
    /// `keysSetBefore` is where the previous agent's time in the panel ends:
    /// a key set later (by the new agent, or for it) stays.
    case newAgent(previousKind: String, previous: String, current: String?, keysSetBefore: Date?)
    /// The conversation the keys were held for is back in its panel: they
    /// go back.
    case returned(keys: [String: String], conversation: String)

    /// Kinds whose wrapper replaces the panel's ref with a placeholder at
    /// every interactive launch. For them an exact id following an exact id
    /// with no placeholder between is one process changing conversation.
    static let kindsWhoseLaunchAlwaysClaims: Set<String> = ["codex", "opencode"]

    /// A new agent process is a wrapper's claim that replaces the panel's
    /// conversation (the launch itself, before the agent runs), or a causal
    /// report (a hook, the agent's own runtime) of another conversation from
    /// another process. An inferred guess from a scrape never moves
    /// identity, and neither does a first conversation: a panel may be given
    /// its address before its agent reports.
    static func between(_ old: ConversationRef?, _ new: ConversationRef?) -> MailboxIdentityTransition {
        guard let old, let new else { return .none }
        // An agent that is still running has not been replaced, whatever
        // else was launched or reported in its panel (a run from its own
        // tools, an agent nested in its terminal).
        if ConversationStore.agentRunIsAlive(old.agentRun) { return .none }
        if old.placeholder {
            // After a launch's placeholder the keys on the panel are the new
            // agent's; what the previous one set was held at the launch.
            // The other placeholder is an agent that let go of its
            // conversation without ending (OpenCode showing no session):
            // it still names that conversation, and the next launch or
            // another kind of agent is a new process.
            guard old.capturedVia != .wrapperClaim,
                  case .string(let previous)? = old.payload?[ConversationLifecyclePayloadKey.invalidatedConversationID],
                  !previous.isEmpty else { return .none }
            if new.placeholder {
                guard new.capturedVia == .wrapperClaim, new.capturedAt > old.capturedAt else { return .none }
                return .newAgent(previousKind: old.kind, previous: previous, current: nil, keysSetBefore: new.capturedAt)
            }
            guard !new.id.isEmpty, new.capturedVia.isCausal, new.kind != old.kind else { return .none }
            return .newAgent(previousKind: old.kind, previous: previous, current: new.id,
                             keysSetBefore: ConversationStore.agentRunStart(new.agentRun))
        }
        guard !old.id.isEmpty else { return .none }
        if new.placeholder {
            guard new.capturedVia == .wrapperClaim else { return .none }
            return .newAgent(previousKind: old.kind, previous: old.id, current: nil,
                             keysSetBefore: old.sessionEndedAt ?? new.capturedAt)
        }
        guard !new.id.isEmpty, new.capturedVia.isCausal,
              old.kind != new.kind || old.id.lowercased() != new.id.lowercased() else { return .none }
        if old.kind == new.kind {
            // One agent process, another conversation.
            if ConversationStore.isSameAgentRun(old.agentRun, new.agentRun) { return .none }
            if kindsWhoseLaunchAlwaysClaims.contains(new.kind) { return .none }
            // The panel's conversation was recorded without its process (an
            // older build, a report that named none), and the process now
            // reporting was already running then.
            if old.agentRun == nil, let started = ConversationStore.agentRunStart(new.agentRun),
               started <= old.identityCaptureTime { return .none }
        }
        return .newAgent(previousKind: old.kind, previous: old.id, current: new.id,
                         keysSetBefore: old.sessionEndedAt ?? ConversationStore.agentRunStart(new.agentRun))
    }

    /// Carry the transition out on the panel's metadata and log each key.
    /// Returns the keys taken off the panel, for the caller to keep.
    @discardableResult
    func apply(panelID: UUID, metadata: PanelMetadataStore) -> [String: String] {
        switch self {
        case .none:
            return [:]
        case .newAgent(_, let previous, _, let keysSetBefore):
            let taken = metadata.takeMailboxIdentity(surfaceId: panelID, setBefore: keysSetBefore)
            guard let workspace = taken.workspaceId else { return [:] }
            for (key, prior) in taken.keys.sorted(by: { $0.key < $1.key }) {
                EventEmitter.shared.emitMailboxIdentityMoved(
                    workspace: workspace, surface: panelID, key: key, value: nil, prior: prior,
                    reason: .newAgent, conversationId: previous)
            }
            return taken.keys
        case .returned(let keys, let conversation):
            let result = metadata.giveBackMailboxIdentity(
                surfaceId: panelID, keys: keys, workspaceHint: JournalCoordinator.shared.target(panelID: panelID))
            guard let workspace = result.workspaceId else { return [:] }
            for (key, value) in result.given.sorted(by: { $0.key < $1.key }) {
                EventEmitter.shared.emitMailboxIdentityMoved(
                    workspace: workspace, surface: panelID, key: key, value: value, prior: nil,
                    reason: .conversationReturned, conversationId: conversation)
            }
            return [:]
        }
    }
}

extension ConversationStore {
    /// The panel metadata this store's mailbox identity moves act on: the
    /// app's for the shared store, a test's own otherwise.
    fileprivate var identityMetadata: PanelMetadataStore? {
        self === Self.shared ? .shared : testIdentityMetadata
    }

    /// The token for one agent process: its PID and, when the kernel still
    /// knows the process, its start time, so a PID used again after a
    /// restart is not taken for the same agent.
    nonisolated static func agentRunToken(pid: Int) -> String? {
        guard pid > 1, pid <= Int(Int32.max) else { return nil }
        let started = JournalOwnerRecovery.processInfo(pid: Int32(pid))?.startTime ?? 0
        return started > 0 ? "pid:\(pid):\(started)" : "pid:\(pid)"
    }

    private nonisolated static func agentRunParts(_ token: String?) -> (pid: Int32, started: UInt64)? {
        guard let parts = token?.split(separator: ":"), parts.count == 3, parts[0] == "pid",
              let pid = Int32(parts[1]), pid > 1, let started = UInt64(parts[2]), started > 0 else { return nil }
        return (pid, started)
    }

    /// Whether two tokens name one agent process. A token whose start time
    /// could not be read (`pid:<n>`) matches the same PID with one.
    nonisolated static func isSameAgentRun(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        if a == b { return true }
        func pid(_ token: String) -> (Substring, Substring?)? {
            let parts = token.split(separator: ":")
            guard (2...3).contains(parts.count), parts[0] == "pid" else { return nil }
            return (parts[1], parts.count == 3 ? parts[2] : nil)
        }
        guard let x = pid(a), let y = pid(b), x.0 == y.0 else { return false }
        return x.1 == nil || y.1 == nil
    }

    /// When the agent process a token names started, if the token says.
    nonisolated static func agentRunStart(_ token: String?) -> Date? {
        agentRunParts(token).map { Date(timeIntervalSince1970: Double($0.started) / 1_000_000) }
    }

    /// Whether the agent process a token names is still running: the same
    /// PID with the same start time.
    nonisolated static func agentRunIsAlive(_ token: String?) -> Bool {
        guard let parts = agentRunParts(token),
              let info = JournalOwnerRecovery.processInfo(pid: parts.pid) else { return false }
        return !info.isZombie && info.startTime == parts.started
    }

    /// Test seam: the metadata a store that is not the shared one acts on.
    func setIdentityMetadataForTesting(_ metadata: PanelMetadataStore?) {
        testIdentityMetadata = metadata
    }

    /// Recovery did not resume this panel's conversation, so no agent in the
    /// panel answers to the identity it set. Take the keys off the panel and
    /// keep them with the conversation, in one actor turn: a report that
    /// lands meanwhile sees either all of it or none.
    ///
    /// Held, not dropped: a skipped resume is often resumed in place a moment
    /// later (the banner's Resume conversation, `c11 restore run`), and that
    /// agent still believes it holds its address.
    ///
    /// `skippedConversationId` is the conversation recovery decided on. When
    /// the panel holds another exact conversation by now (an agent started
    /// there since), the keys on it are that agent's and stay.
    ///
    /// A conversation whose agent is running is not skipped, whatever the
    /// verdict said when it was reached: its process is alive, or it has
    /// reported live since `decidedAt` (the operator resumed it by hand
    /// first). Its keys stay.
    @discardableResult
    func holdMailboxIdentity(surfaceId: String, skippedConversationId: String?,
                             decidedAt: Date = Date()) -> [String: String] {
        guard !ConversationStorePolicy.isDisabled,
              let metadata = identityMetadata, let panelID = UUID(uuidString: surfaceId) else { return [:] }
        var holder: ConversationRef?
        if let active = bySurface[surfaceId]?.active, !active.placeholder, !active.id.isEmpty {
            guard let skippedConversationId, active.id.lowercased() == skippedConversationId.lowercased() else { return [:] }
            let reportedSince = active.state == .alive && active.capturedVia.isCausal && active.capturedAt >= decidedAt
            if reportedSince || Self.agentRunIsAlive(active.agentRun) { return [:] }
            holder = active
        }
        // What is kept is exactly what was taken off the panel.
        let taken = metadata.takeMailboxIdentity(surfaceId: panelID)
        if let holder, !taken.keys.isEmpty, var snapshot = bySurface[surfaceId] {
            snapshot.hold(taken.keys, kind: holder.kind, id: holder.id)
            bySurface[surfaceId] = snapshot
        }
        if let workspace = taken.workspaceId {
            for (key, prior) in taken.keys.sorted(by: { $0.key < $1.key }) {
                EventEmitter.shared.emitMailboxIdentityMoved(
                    workspace: workspace, surface: panelID, key: key, value: nil, prior: prior,
                    reason: .resumeSkipped, conversationId: holder?.id)
            }
        }
        return taken.keys
    }

    /// Fire-and-forget from the main actor's recovery decisions.
    nonisolated static func holdMailboxIdentityAfterSkippedResume(panelID: UUID, conversationId: String?) {
        let decidedAt = Date()
        Task {
            await shared.holdMailboxIdentity(surfaceId: panelID.uuidString, skippedConversationId: conversationId,
                                             decidedAt: decidedAt)
        }
    }

    /// c11 typed the resume of this panel's conversation and the terminal
    /// took it. Agents that never report their conversation (and a resumed
    /// one that has no reason to report again) get their identity back here.
    nonisolated static func returnMailboxIdentityAfterTypedResume(panelID: UUID) {
        Task { await shared.returnHeldMailboxIdentity(surfaceId: panelID.uuidString) }
    }

    /// Give the panel's conversation the identity held for it.
    func returnHeldMailboxIdentity(surfaceId: String) {
        guard var snapshot = bySurface[surfaceId],
              let active = snapshot.active, !active.placeholder,
              // Two panels claiming one conversation: neither is believed yet.
              !active.isQuarantined,
              let held = snapshot.releaseHeld(for: active) else { return }
        bySurface[surfaceId] = snapshot
        guard let metadata = identityMetadata, let panelID = UUID(uuidString: surfaceId) else { return }
        MailboxIdentityTransition.returned(keys: held.keys, conversation: active.id)
            .apply(panelID: panelID, metadata: metadata)
    }

    /// After a live report from an agent itself (a hook, its runtime): if
    /// the panel's conversation is the one that reported and identity is
    /// held for it, give the keys back. A scrape's guess and a report the
    /// store did not take change nothing, and what is held for other
    /// conversations stays held.
    func noteLiveReport(surfaceId: String, kind: String, id: String) {
        guard let active = bySurface[surfaceId]?.active, !active.placeholder, active.capturedVia.isCausal,
              active.kind == kind, active.id.lowercased() == id.lowercased(), active.state == .alive else { return }
        returnHeldMailboxIdentity(surfaceId: surfaceId)
    }
}

