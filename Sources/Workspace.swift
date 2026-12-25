import Foundation
import SwiftUI
import AppKit
import Bonsplit
import Combine
import CryptoKit
import Darwin
import Network

func cmuxSurfaceContextName(_ context: ghostty_surface_context_e) -> String {
    switch context {
    case GHOSTTY_SURFACE_CONTEXT_WINDOW:
        return "window"
    case GHOSTTY_SURFACE_CONTEXT_TAB:
        return "tab"
    case GHOSTTY_SURFACE_CONTEXT_SPLIT:
        return "split"
    default:
        return "unknown(\(context))"
    }
}

func c11CurrentSurfaceFontSizePoints(_ surface: ghostty_surface_t) -> Float? {
    // Font inheritance runs on main before native creation. Quicklook consults
    // renderer-owned font faces and can wait for glyph rasterization; the
    // surface's main-thread font-size scalar is the authoritative zoom value.
    let points = ghostty_surface_font_size(surface)
    guard points > 0 else { return nil }
    return points
}

func cmuxInheritedSurfaceConfig(
    sourceSurface: ghostty_surface_t,
    context: ghostty_surface_context_e
) -> ghostty_surface_config_s {
    let inherited = ghostty_surface_inherited_config(sourceSurface, context)
    var config = inherited

    // Make runtime zoom inheritance explicit, even when Ghostty's
    // inherit-font-size config is disabled.
    let runtimePoints = c11CurrentSurfaceFontSizePoints(sourceSurface)
    if let points = runtimePoints {
        config.font_size = points
    }

#if DEBUG
    let inheritedText = String(format: "%.2f", inherited.font_size)
    let runtimeText = runtimePoints.map { String(format: "%.2f", $0) } ?? "nil"
    let finalText = String(format: "%.2f", config.font_size)
    dlog(
        "zoom.inherit context=\(cmuxSurfaceContextName(context)) " +
        "inherited=\(inheritedText) runtime=\(runtimeText) final=\(finalText)"
    )
#endif

    return config
}

struct SidebarStatusEntry {
    /// The same entry, last reported at `date` (a heartbeat: the value stands).
    func reported(at date: Date) -> SidebarStatusEntry {
        SidebarStatusEntry(key: key, value: value, icon: icon, color: color, url: url, priority: priority,
                           format: format, timestamp: date, staleFromRestart: false)
    }

    let key: String
    let value: String
    let icon: String?
    let color: String?
    let url: URL?
    let priority: Int
    let format: SidebarMetadataFormat
    let timestamp: Date
    /// True when this entry was rebuilt from a session snapshot on restart.
    /// The process that last wrote it is gone, so the value is shown with
    /// reduced emphasis until the next real write clears the flag. See the
    /// stale→live override in `TerminalController.shouldReplaceStatusEntry`.
    let staleFromRestart: Bool

    init(
        key: String,
        value: String,
        icon: String? = nil,
        color: String? = nil,
        url: URL? = nil,
        priority: Int = 0,
        format: SidebarMetadataFormat = .plain,
        timestamp: Date = Date(),
        staleFromRestart: Bool = false
    ) {
        self.key = key
        self.value = value
        self.icon = icon
        self.color = color
        self.url = url
        self.priority = priority
        self.format = format
        self.timestamp = timestamp
        self.staleFromRestart = staleFromRestart
    }
}

struct SidebarMetadataBlock {
    let key: String
    let markdown: String
    let priority: Int
    let timestamp: Date
}

enum SidebarMetadataFormat: String {
    case plain
    case markdown
}

private struct SessionAreaRestoreEntry {
    let paneId: PaneID
    let snapshot: SessionAreaLayoutSnapshot
}

struct WorkspaceRemoteDaemonManifest: Decodable, Equatable {
    struct Entry: Decodable, Equatable {
        let goOS: String
        let goArch: String
        let assetName: String
        let downloadURL: String
        let sha256: String
    }

    let schemaVersion: Int
    let appVersion: String
    let releaseTag: String
    let releaseURL: String
    let checksumsAssetName: String
    let checksumsURL: String
    let entries: [Entry]

    func entry(goOS: String, goArch: String) -> Entry? {
        entries.first { $0.goOS == goOS && $0.goArch == goArch }
    }
}

extension Workspace {
    nonisolated static let remoteDaemonManifestInfoKey = WorkspaceRemoteSessionController.remoteDaemonManifestInfoKey

    nonisolated static func remoteDaemonManifest(from infoDictionary: [String: Any]?) -> WorkspaceRemoteDaemonManifest? {
        WorkspaceRemoteSessionController.remoteDaemonManifest(from: infoDictionary)
    }

    nonisolated static func remoteDaemonCachedBinaryURL(
        version: String,
        goOS: String,
        goArch: String,
        fileManager: FileManager = .default
    ) throws -> URL {
        try WorkspaceRemoteSessionController.remoteDaemonCachedBinaryURL(
            version: version,
            goOS: goOS,
            goArch: goArch,
            fileManager: fileManager
        )
    }

    func sessionSnapshot(
        includeScrollback: Bool,
        conversationsByPanelId injectedConversations: [String: PanelConversations]? = nil
    ) -> SessionWorkspaceSnapshot {
        let tree = bonsplitController.treeSnapshot()
        let layout = sessionLayoutSnapshot(from: tree)

        let orderedPanelIds = sidebarOrderedPanelIds()
        var seen: Set<UUID> = []
        var allPanelIds: [UUID] = []
        for panelId in orderedPanelIds where seen.insert(panelId).inserted {
            allPanelIds.append(panelId)
        }
        for panelId in panels.keys.sorted(by: { $0.uuidString < $1.uuidString }) where seen.insert(panelId).inserted {
            allPanelIds.append(panelId)
        }

        // C11-24: bulk-read conversation refs once from the actor before
        // building any panel snapshots. Replaces the per-panel sync-bridge
        // that deadlocked because the spawned `Task` inherited
        // `@MainActor` isolation from this `@MainActor` class and could
        // not run while main was blocked on the semaphore wait. Single
        // `Task.detached` breaks the isolation inheritance; one
        // round-trip per save instead of N.
        //
        // C11-170: the store snapshot is *global* (all panels across all
        // workspaces), so a full-app `session.save` iterating W workspaces
        // used to fire W independent `Task.detached` + 2s-semaphore reads —
        // one per workspace, each an independent timeout dice-roll on the
        // main thread. Under the concurrent load the TEL/EVT telemetry now
        // generates during pane build, some of those reads missed the
        // window and the workspace persisted an empty `surface_conversations`
        // (dropped `active` refs → RES acceptance-harness flake). The caller
        // (`AppDelegate.buildSessionSnapshot`) now reads the store once and
        // injects the same map into every workspace; the self-read below is
        // the fallback for the standalone call sites that snapshot a single
        // workspace (DebugHandlers).
        let conversationsByPanelId = injectedConversations
            ?? Workspace.readConversationsByPanelIdSync()

        let panelSnapshots = allPanelIds
            .prefix(SessionPersistencePolicy.maxPanelsPerWorkspace)
            .compactMap { sessionPanelSnapshot(
                panelId: $0,
                includeScrollback: includeScrollback,
                conversationsByPanelId: conversationsByPanelId
            ) }

        let statusSnapshots = statusEntries.values.map(statusEntryWithReportedTime)
            .sorted { lhs, rhs in lhs.key < rhs.key }
            .map { entry in
                SessionStatusEntrySnapshot(
                    key: entry.key,
                    value: entry.value,
                    icon: entry.icon,
                    color: entry.color,
                    timestamp: entry.timestamp.timeIntervalSince1970,
                    url: entry.url?.absoluteString,
                    priority: entry.priority == 0 ? nil : entry.priority,
                    format: entry.format == .plain ? nil : entry.format.rawValue,
                    staleFromRestart: entry.staleFromRestart ? true : nil
                )
            }
        let logSnapshots = logEntries.map { entry in
            SessionLogEntrySnapshot(
                message: entry.message,
                level: entry.level.rawValue,
                source: entry.source,
                timestamp: entry.timestamp.timeIntervalSince1970
            )
        }

        let progressSnapshot = progress.map { progress in
            SessionProgressSnapshot(
                value: progress.value,
                label: progress.label,
                timestamp: progress.timestamp.timeIntervalSince1970
            )
        }
        let gitBranchSnapshot = gitBranch.map { branch in
            SessionGitBranchSnapshot(branch: branch.branch, isDirty: branch.isDirty)
        }

        let metadataSnapshot = WorkspaceMetadataStore.shared.persistenceSnapshot(workspaceId: id)

        return SessionWorkspaceSnapshot(
            id: id,
            processTitle: processTitle,
            customTitle: customTitle,
            stableDefaultTitle: stableDefaultTitle,
            customColor: customColor,
            isPinned: isPinned,
            groupId: groupId,
            currentDirectory: currentDirectory,
            rootDirectory: rootDirectory,
            rootAdoptionArmed: rootAdoptionArmed,
            currentDirectoryIsRemoteReport: currentDirectoryIsRemoteReport ? true : nil,
            focusedPanelId: focusedPanelId,
            layout: layout,
            panels: panelSnapshots,
            statusEntries: statusSnapshots,
            logEntries: logSnapshots,
            progress: progressSnapshot,
            gitBranch: gitBranchSnapshot,
            metadata: metadataSnapshot.metadata,
            metadataValues: metadataSnapshot.metadataValues,
            metadataSources: metadataSnapshot.metadataSources,
            hcShard: HCShardPlacement.shared.shard(forWorkspace: id).map { HCShardID(index: $0) }
        )
    }

    func restoreSessionSnapshot(_ savedSnapshot: SessionWorkspaceSnapshot) {
        isApplyingSessionSnapshot = true
        defer { isApplyingSessionSnapshot = false }
        let (snapshot, drops) = SessionRestoreNormalization.normalize(savedSnapshot)
        // C11H-67: placement and each terminal's shard come back before any
        // surface starts, so restore resolves every panel on its own shard.
        let shardPool = HCBackendComposition.shared.pool
        HCShardPlacement.shared.seed(workspace: id, shard: snapshot.hcShard?.index)
        // Register the whole workspace before constructing any native surface.
        // An old/keyless snapshot still resolves labels and durable intents.
        for panel in snapshot.panels where panel.type == .terminal {
            // C11H-92: a session this app does not have is an unknown shard, never S0.
            shardPool?.seedRestored(panel: panel.id, savedSession: panel.terminal?.hcSession)
            do {
                if let identity = try (panel.terminal ?? SessionTerminalPanelSnapshot()).seedHCRestore(
                    panelID: panel.id, backendActive: HCBackendComposition.shared.session != nil
                ) {
                    // C11H-38: a terminal restored by the launch's own startup
                    // restore gets one launch-scoped resolution (see
                    // LaunchRestoreMarks). A later restore (reopen, move) does not.
                    if identity.persistence == .persistent,
                       AppDelegate.shared?.isApplyingStartupSessionRestore == true {
                        launchRestoreMarks.mark(panel.id)
                    }
                }
            } catch {
                NSLog("hc.restore.invalid_identity panel=%@", panel.id.uuidString)
            }
        }
        for drop in drops {
            NSLog("%@", drop.diagnostic(workspaceId: snapshot.id))
        }
        restoredTerminalScrollbackByPanelId.removeAll(keepingCapacity: false)

        let normalizedCurrentDirectory = snapshot.currentDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !normalizedCurrentDirectory.isEmpty {
            currentDirectory = normalizedCurrentDirectory
            // C11H-363: the directory's provenance travels with it.
            let remote = snapshot.currentDirectoryIsRemoteReport ?? false
            if currentDirectoryIsRemoteReport != remote { currentDirectoryIsRemoteReport = remote }
        }
        restoreRootDirectory(snapshot.rootDirectory, adoptionArmed: snapshot.rootAdoptionArmed)

        let panelSnapshotsById = Dictionary(uniqueKeysWithValues: snapshot.panels.map { ($0.id, $0) })
        let leafEntries = restoreSessionLayout(snapshot.layout)
        // Panel UUIDs are stable across restart: `createPanel` threads each
        // `snapshot.id` into the panel constructor, so a restored panel keeps
        // the snapshot's id. Restore paths key directly on the snapshot id.

        for entry in leafEntries {
            restorePane(
                entry.paneId,
                snapshot: entry.snapshot,
                panelSnapshotsById: panelSnapshotsById
            )
        }

        restoreSurfaceMetadataFromSnapshot(panels: snapshot.panels)
        // C11H-209: settled host-end decisions come back before any terminal
        // resolves, so a resolution never decides them again.
        for panelSnapshot in snapshot.panels {
            guard let saved = panelSnapshot.terminal?.hcHostEnd,
                  let terminal = panels[panelSnapshot.id] as? TerminalPanel else { continue }
            terminal.restoreSavedHostEnd(saved)
        }
        syncSurfacePanelActivityStates()

        // CMUX-11 Phase 3: rehydrate PaneMetadataStore entries from each
        // restored leaf and prune any pane metadata not in the live set.
        restoreAreaMetadataFromSnapshot(leafEntries: leafEntries)
        prunePaneMetadata(validPaneIds: Set(bonsplitController.allPaneIds.map { $0.id }))

        pruneSurfaceMetadata(validSurfaceIds: Set(panels.keys))

        // C11-25 review fix I1: rehydrate per-surface lifecycle from the
        // canonical metadata mirror. The blueprint-apply restore path
        // (`WorkspaceLayoutExecutor.apply`) already calls this; the
        // session-snapshot restore path used by `TabManager` /
        // `TerminalController` / `AppDelegate` did not, so a hibernated
        // browser restored on app relaunch landed with
        // `lifecycle_state == "hibernated"` in metadata but was running
        // as `.active` in runtime. Operator intent was silently dropped.
        restoreLifecycleStateFromMetadata()

        applySessionDividerPositions(snapshotNode: snapshot.layout, liveNode: bonsplitController.treeSnapshot())

        // A numbered default follows this process's `workspace:N` ref, which
        // restarts at launch, so the saved number is re-derived, not restored.
        let restoredStableDefaultTitle = snapshot.stableDefaultTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        stableDefaultTitle = restoredStableDefaultTitle.isEmpty ? nil : Self.numberedDefaultTitle(ordinal: displayOrdinal)
        applyProcessTitle(snapshot.processTitle)
        setCustomTitle(snapshot.customTitle, recordRename: false)
        setCustomColor(snapshot.customColor)
        isPinned = snapshot.isPinned
        groupId = snapshot.groupId
        do {
            try WorkspaceMetadataStore.shared.restoreMetadata(workspaceId: id, legacy: snapshot.metadata,
                values: snapshot.metadataValues, sources: snapshot.metadataSources)
        } catch {
            // The store retained the exact saved fields for the next autosave.
            NSLog("workspace.metadata.restore retained workspace=%@ code=%@", id.uuidString,
                  WorkspaceMetadataStore.rejectionCategory(error))
        }
        refreshMetadataProjection()

        // Tier 1 Phase 3: restore `statusEntries` from the snapshot, stamping
        // each entry with `staleFromRestart: true` so the sidebar can render
        // them with reduced emphasis until the agent re-announces the value.
        // `agentPIDs` stays cleared — a PID from a prior boot is meaningless.
        statusEntries = snapshot.statusEntries.reduce(into: [:]) { acc, snap in
            let url = snap.url.flatMap { URL(string: $0) }
            let format = snap.format.flatMap { SidebarMetadataFormat(rawValue: $0) } ?? .plain
            acc[snap.key] = SidebarStatusEntry(
                key: snap.key,
                value: snap.value,
                icon: snap.icon,
                color: snap.color,
                url: url,
                priority: snap.priority ?? 0,
                format: format,
                timestamp: Date(timeIntervalSince1970: snap.timestamp),
                staleFromRestart: true
            )
        }
        clearAgentPIDs()
        logEntries = snapshot.logEntries.map { entry in
            SidebarLogEntry(
                message: entry.message,
                level: SidebarLogLevel(rawValue: entry.level) ?? .info,
                source: entry.source,
                timestamp: Date(timeIntervalSince1970: entry.timestamp)
            )
        }
        // C11-162 (MAJOR-2): restore the original write time so a restored
        // progress bar carries its real age instead of appearing freshly written.
        // Falls back to now for pre-existing snapshots that lack the field.
        progress = snapshot.progress.map {
            SidebarProgressState(
                value: $0.value,
                label: $0.label,
                timestamp: $0.timestamp.map { Date(timeIntervalSince1970: $0) } ?? Date()
            )
        }
        gitBranch = snapshot.gitBranch.map { SidebarGitBranchState(branch: $0.branch, isDirty: $0.isDirty) }

        recomputeListeningPorts()

        if let focusedPanelId = snapshot.focusedPanelId,
           panels[focusedPanelId] != nil {
            focusPanel(focusedPanelId)
        } else if let fallbackFocusedPanelId = self.focusedPanelId, panels[fallbackFocusedPanelId] != nil {
            focusPanel(fallbackFocusedPanelId)
        } else {
            scheduleFocusReconcile()
        }

        if workspaceCreationPendingRestore {
            workspaceCreationPendingRestore = false
            EventEmitter.shared.emitWorkspaceCreated(workspace: id, title: title, rootDirectory: rootDirectory)
        }

        // C11-24: schedule agent-resume for restored terminal surfaces that
        // carry a ConversationRef in the store. The dispatch is deferred so
        // Ghostty PTYs + their shells have time to come up;
        // `CMUX_DISABLE_AGENT_RESTART=1` suppresses the whole pass. Layout/
        // metadata/status restore above is independent — failures here
        // cannot break a normal restore.
        //
        // Kill switch (`CMUX_DISABLE_CONVERSATION_STORE=1`): falls back to
        // the legacy AgentRestartRegistry path for snapshots already
        // containing `claude.session_id` reserved metadata (i.e., 0.43.0
        // / 0.44.0-pre captures). New 0.44.0+ sessions captured under
        // the kill switch do NOT capture (claude-hook session-start no
        // longer writes that key), so they will not resume on restart.
        // The kill switch is a one-release safety net for already-captured
        // state, not a full rollback. Removed in 0.46.0 / v1.1 alongside
        // the legacy claude.session_id metadata bridge.
        if ConversationStorePolicy.isDisabled {
            if StartupConversationAudit.shared.mode != .noResume {
                scheduleAgentRestartLegacy(
                    from: snapshot,
                    registry: .phase1
                )
            }
        } else {
            scheduleAgentRestart(
                from: snapshot,
                registry: ConversationStrategyRegistry.v1
            )
        }
    }

    /// Legacy fallback path used only when CMUX_DISABLE_CONVERSATION_STORE=1.
    /// Reads the legacy `claude.session_id` reserved metadata directly from
    /// the panel snapshot via AgentRestartRegistry. Removed in 0.46.0/v1.1.
    private func scheduleAgentRestartLegacy(
        from snapshot: SessionWorkspaceSnapshot,
        registry: AgentRestartRegistry
    ) {
        guard SessionPersistencePolicy.agentRestartOnRestoreEnabled else { return }
        var commands: [(panelId: UUID, command: String)] = []
        for panelSnapshot in snapshot.panels {
            guard panelSnapshot.type == .terminal else { continue }
            let meta = Workspace.stringValues(from: panelSnapshot.metadata)
            let terminalType = meta[PanelMetadataKeyName.terminalType]
            let sessionId = meta[PanelMetadataKeyName.claudeSessionId]
            guard let command = registry.resolveCommand(
                terminalType: terminalType,
                sessionId: sessionId,
                metadata: meta
            ) else { continue }
            commands.append((panelId: panelSnapshot.id, command: command))
        }
        guard !commands.isEmpty else { return }
        // C11-156: stagger resumes (see scheduleAgentRestart) so the legacy
        // path doesn't herd either.
        let base = SessionPersistencePolicy.agentRestartDelay
        let stagger = SessionPersistencePolicy.agentRestartStagger
        for (index, (panelId, command)) in commands.enumerated() {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + base + Double(index) * stagger
            ) { [weak self] in
                guard let self,
                      let terminalPanel = self.panels[panelId] as? TerminalPanel,
                      self.isUntouchedShell(panelId, idleShellRequired: false) else {
                    return
                }
                // The legacy metadata fallback has no authoritative ended
                // proof. It must never type into a persistent survivor.
                guard terminalPanel.hcIdentity?.persistence != .persistent else { return }
                TextBoxSubmit.send(command, via: terminalPanel.surface)
            }
        }
    }

    /// C11-24: synchronous bulk read of the `ConversationStore` for use
    /// from `@MainActor` contexts (snapshot capture, restore, dirty-boot
    /// transitions). Uses `Task.detached` so the spawned task does NOT
    /// inherit `@MainActor` isolation from the caller — otherwise the
    /// task body could not run while the calling thread blocks on the
    /// semaphore wait, deadlocking until the timeout. The previous
    /// pattern (`Task { await actor.method(); sema.signal() }`) was
    /// buggy in every `@MainActor` call site; per-panel snapshot capture
    /// hit it once per panel per save and produced empty conversation
    /// state in every persisted snapshot. Verified by reproducer at
    /// `notes/c11-24-snapshot-capture-bug.md`.
    ///
    /// `nonisolated` so it can be called without an actor hop and
    /// without inheriting the caller's isolation. The actor call inside
    /// `Task.detached` still hops to `ConversationStore`'s executor in
    /// the normal way.
    nonisolated static func readConversationsByPanelIdSync(
        timeout: TimeInterval = 2.0
    ) -> [String: PanelConversations] {
        readConversationsByPanelIdSyncIfCompleted(timeout: timeout) ?? [:]
    }

    /// The same read, but nil when it did not complete in time. A caller that
    /// persists the result must skip the write on nil: an empty map would
    /// erase every panel's ref (C11-468).
    nonisolated static func readConversationsByPanelIdSyncIfCompleted(
        timeout: TimeInterval = 2.0
    ) -> [String: PanelConversations]? {
        guard !ConversationStorePolicy.isDisabled else { return [:] }
        let outcome = BoundedLifecycleWait.run(timeout: timeout) {
            // Never hand a persistence boundary an unseeded store.
            await StartupConversationAudit.shared.awaitSeeded()
            return await ConversationStore.shared.snapshot()
        }
        guard case .completed(let conversations) = outcome else { return nil }
        return conversations
    }

    typealias RestartCommand = (panelId: UUID, action: ResumeAction, conversation: ConversationRef)

    /// Restore planning for one workspace: the resume commands to stagger now,
    /// and the panels whose skip may still turn into a command once their
    /// kind's startup scrape lands.
    struct RestartPlan {
        var commands: [RestartCommand] = []
        var awaitingScrape: [UUID] = []
    }

    /// C11-24: collect ResumeActions for terminal panels by consulting the
    /// `ConversationStore`. Each panel's active ref goes through the shared
    /// `ResumeDecisionEngine`; every decided panel emits one
    /// `conversation.resume.decision` and records its launch outcome.
    ///
    /// Internal (not private) so unit tests can exercise it without going
    /// through the full live workspace restore path.
    func pendingRestartPlans(
        from snapshot: SessionWorkspaceSnapshot,
        registry: ConversationStrategyRegistry,
        mode: ResumeRecoveryMode? = nil,
        conversations: [String: PanelConversations]? = nil
    ) -> [RestartCommand] {
        restartPlan(
            from: snapshot,
            registry: registry,
            mode: mode ?? StartupConversationAudit.shared.mode,
            conversations: conversations ?? Workspace.readConversationsByPanelIdSync(timeout: 1.0)
        ).commands
    }

    /// `awaitingScrape` names the panels whose ref still depends on a startup
    /// scrape. Their decision is held, not emitted, until the scrape settles
    /// (`resumeAfterStartupScrape`).
    func restartPlan(
        from snapshot: SessionWorkspaceSnapshot,
        registry: ConversationStrategyRegistry,
        mode: ResumeRecoveryMode,
        conversations: [String: PanelConversations],
        awaitingScrape: Set<String> = [],
        candidacy: ((UUID) -> LaunchResumeCandidacy)? = nil
    ) -> RestartPlan {
        guard SessionPersistencePolicy.agentRestartOnRestoreEnabled else { return RestartPlan() }
        var plan = RestartPlan()
        for panelSnapshot in snapshot.panels {
            guard panelSnapshot.type == .terminal else { continue }
            let key = panelSnapshot.id.uuidString
            // C11H-98: before any decision. A terminal hc kept live with an
            // agent in its foreground is kept, never planned; a persistent hc
            // terminal is decided by its own recovery once hc says whether it
            // ended (`persistentLifecycleChanged`), never from the snapshot.
            switch (candidacy ?? launchResumeCandidacy)(panelSnapshot.id) {
            case .liveAgent(let agentKind):
                keepLiveAgent(panelId: panelSnapshot.id, agentKind: agentKind,
                              conversation: conversations[key]?.active, stage: "plan")
                continue
            case .hcRecovery:
                continue
            case .candidate:
                break
            }
            // A placeholder or inferred ref is decided once its scrape lands:
            // the scrape may replace a stale inferred id or prove ambiguity.
            if awaitingScrape.contains(key) {
                plan.awaitingScrape.append(panelSnapshot.id)
                launchResumeOutcomes[panelSnapshot.id] = .awaitingScrape
                continue
            }
            guard let ref = conversations[key]?.active else {
                let persistedRef = panelSnapshot.surfaceConversations?.active
                let metadataKind = Self.stringValues(from: panelSnapshot.metadata)[
                    PanelMetadataKeyName.terminalType
                ]?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let kind = persistedRef?.kind ?? metadataKind,
                      !kind.isEmpty,
                      registry.contains(kind: kind) else { continue }
                recordLaunchResumeDecision(
                    panelId: panelSnapshot.id,
                    kind: kind,
                    conversationId: persistedRef?.id,
                    mode: mode,
                    decision: .skip(
                        code: .conversationUnavailable,
                        reason: "no active conversation in restore store"
                    )
                )
                continue
            }
            let decision = Self.resumeDecision(for: ref, registry: registry, mode: mode)
            recordLaunchResumeDecision(
                panelId: panelSnapshot.id,
                kind: ref.kind,
                conversationId: ref.id,
                mode: mode,
                decision: decision
            )
            guard case .command(let command) = decision else { continue }
            plan.commands.append((
                panelId: panelSnapshot.id,
                action: .typeCommand(
                    text: command.text,
                    submitWithReturn: command.submitWithReturn
                ),
                conversation: ref
            ))
        }
        return plan
    }

    /// The shared decision for one ref this launch. Pure: app restore, the
    /// late-scrape path and `c11 conversation resume` all call it. A dirty
    /// launch reads transcript evidence from the store's crash-recovery
    /// diagnostic unless the caller already statted it.
    nonisolated static func resumeDecision(
        for ref: ConversationRef,
        registry: ConversationStrategyRegistry,
        mode: ResumeRecoveryMode,
        transcriptEvidence evidenceOverride: ResumeTranscriptEvidence? = nil
    ) -> ResumeDecision {
        guard let strategy = registry.strategy(forKind: ref.kind) else {
            return .skip(
                code: .strategyUnavailable,
                reason: "no registered resume strategy for kind \(ref.kind)"
            )
        }
        let fallbackCommand: ResumeCommand?
        if case .typeCommand(let text, let submit) = strategy.resume(ref: ref) {
            fallbackCommand = ResumeCommand(text: text, submitWithReturn: submit)
        } else {
            fallbackCommand = nil
        }
        return ResumeDecisionEngine.decide(ResumeDecisionInput(
            mode: mode,
            ownership: resumeOwnership(for: ref),
            kind: ref.kind,
            id: ref.id,
            placeholder: ref.placeholder,
            state: ResumePersistedState(rawValue: ref.state.rawValue) ?? .unsupported,
            exactIDValid: strategy.isValidId(ref.id),
            transcriptEvidence: mode == .dirty
                ? evidenceOverride ?? transcriptEvidence(for: ref, mode: mode)
                : .notRequired,
            diagnosticReason: ref.diagnosticReason,
            fallbackCommand: fallbackCommand
        ))
    }

    /// What this launch did with each restored agent panel; the targets of
    /// `c11 conversation resume --all-skipped`. Main-actor, not published.
    enum LaunchResumeOutcome: Equatable {
        case awaitingScrape
        case resumed
        case skipped(code: ResumeSkipCode, reason: String)
        /// C11H-98/99: the agent never stopped; hc kept its terminal live.
        /// Not a resume candidate, and not a skip.
        case kept(agentKind: String)
    }

    /// C11H-98: whether the launch's snapshot pass may decide a resume for a
    /// panel at all.
    enum LaunchResumeCandidacy: Equatable {
        /// An ordinary restored terminal: decide from the snapshot.
        case candidate
        /// hc reports an agent in the foreground of its live terminal.
        case liveAgent(String)
        /// A persistent hc terminal whose lifecycle decides (an ended terminal
        /// resumes once through `persistentLifecycleChanged`; a survivor never).
        case hcRecovery
    }

    /// The agent hc reports in the foreground of this panel's running
    /// terminal right now, or nil. A terminal on another machine reads that
    /// machine's report (C11H-87), never local process state.
    func hcLiveAgentKind(panelId: UUID) -> String? {
        if let owns = hcRemoteAgentOwnsTerminal[panelId] {
            guard owns, let foreground = hcRemoteForeground[panelId],
                  let kind = HCRemoteStatus.classification(foreground),
                  AgentIdentityPolicy.isAgentKind(kind) else { return nil }
            return kind
        }
        guard let runtime = (panels[panelId] as? TerminalPanel)?.hcSession,
              case .live(let record) = runtime.lifecycle else { return nil }
        return HCLiveAgent.kind(record)
    }

    func launchResumeCandidacy(_ panelId: UUID) -> LaunchResumeCandidacy {
        if let agentKind = hcLiveAgentKind(panelId: panelId) { return .liveAgent(agentKind) }
        if (panels[panelId] as? TerminalPanel)?.hcIdentity != nil
            || HCPanelRestoreState.shared.entry(for: panelId)?.identity.persistence == .persistent {
            return .hcRecovery
        }
        return .candidate
    }

    /// Record a live agent as kept and log the refusal as its own event, once
    /// per panel and kind.
    func keepLiveAgent(panelId: UUID, agentKind: String, conversation: ConversationRef?, stage: String) {
        guard launchResumeOutcomes[panelId] != .kept(agentKind: agentKind) else { return }
        launchResumeOutcomes[panelId] = .kept(agentKind: agentKind)
        EventEmitter.shared.emitConversationResumeRefused(
            workspace: id, surface: panelId, agentKind: agentKind,
            conversationKind: conversation?.kind, conversationId: conversation?.id, stage: stage)
    }

    nonisolated static func liveAgentRefusal(_ agentKind: String) -> String {
        String(format: String(localized: "conversation.resume.liveAgent",
            defaultValue: "%@ is still running in this terminal, so it was not resumed."), agentKind)
    }

    func recordLaunchResumeDecision(
        panelId: UUID,
        kind: String,
        conversationId: String?,
        mode: ResumeRecoveryMode,
        decision: ResumeDecision
    ) {
        resumeDecisionCounts[panelId, default: 0] += 1
        if case .skip(let code, let reason) = decision {
            launchResumeOutcomes[panelId] = .skipped(code: code, reason: reason)
            // C11-586: no agent in this panel answers to the mailbox identity
            // the skipped conversation set. It is kept with that conversation.
            ConversationStore.holdMailboxIdentityAfterSkippedResume(panelID: panelId, conversationId: conversationId)
        }
        EventEmitter.shared.emitConversationResumeDecision(
            workspace: id,
            surface: panelId,
            kind: kind,
            conversationId: conversationId,
            mode: mode,
            decision: decision
        )
    }

    /// A panel nobody has used since launch: no operator keystroke, and a
    /// shell idle at its prompt, or a terminal that has not started yet (the
    /// command queues until it does, as at restore). Only such a panel may
    /// receive a resume decided after restore (a late scrape,
    /// `c11 conversation resume`).
    ///
    /// The restore-time resume (typed `agentRestartDelay` after restore, while
    /// shells may still be starting) passes `idleShellRequired: false`, which
    /// also accepts an attached shell that has not reported its state yet.
    func isUntouchedShell(_ panelId: UUID, idleShellRequired: Bool = true) -> Bool {
        guard let panel = panels[panelId] as? TerminalPanel,
              panel.surface.lastOperatorKeyAt == nil,
              panel.permitsConversationResume else { return false }
        switch panelShellActivityStates[panelId] ?? .unknown {
        case .promptIdle:
            return true
        case .commandRunning:
            return false
        case .unknown:
            return !idleShellRequired || panel.surface.surface == nil
        }
    }

    /// Recheck the process-local writer evidence immediately before a delayed
    /// resume is submitted. The writer surface must have an exact causal
    /// ConversationRef and must still own its terminal through c11's
    /// MailboxAgentForeground check; a live shell PID alone is not evidence.
    static func resumeActionBeforeSubmission(
        _ action: ResumeAction,
        conversation: ConversationRef,
        targetSurfaceId: UUID,
        conversationsBySurface: [String: PanelConversations],
        liveAttributedAgentSurfaceIds: Set<UUID>
    ) -> ResumeAction {
        guard case .typeCommand = action else { return action }
        let hasLiveWriter = conversationsBySurface.contains { rawSurfaceId, conversations in
            guard let surfaceId = UUID(uuidString: rawSurfaceId),
                  surfaceId != targetSurfaceId,
                  liveAttributedAgentSurfaceIds.contains(surfaceId),
                  let active = conversations.active,
                  active.kind == conversation.kind,
                  active.id == conversation.id,
                  active.hasCausalExactEvidence else {
                return false
            }
            return true
        }
        guard !hasLiveWriter else {
            return .skip(reason: "live conversation writer remains on another c11 surface")
        }
        return action
    }

    nonisolated static func resumeOwnership(
        for ref: ConversationRef
    ) -> ResumeOwnershipStatus {
        if let quarantine = ref.quarantineReason {
            switch quarantine {
            case .duplicateInferredIdentity, .conflictingCausalIdentity, .displacedByCausalOwner:
                return .duplicate
            case .sameCwdWithoutCausalIdentity, .ambiguousGlobalAssignment:
                return .ambiguous
            }
        }
        // Startup audit completion is a separate ResumeDecisionInput axis.
        // Once complete, an unquarantined singleton is uniquely owned
        // regardless of placeholder/lifecycle state; the shared decision
        // engine must reach those later gates so app and CLI emit the same
        // typed placeholder or state-not-resumable skip.
        return .unique
    }

    nonisolated static func transcriptEvidence(
        for ref: ConversationRef,
        mode: ResumeRecoveryMode
    ) -> ResumeTranscriptEvidence {
        guard mode == .dirty else { return .notRequired }
        let diagnostic = ref.diagnosticReason?.lowercased() ?? ""
        if diagnostic.contains("transcript verified") { return .verified }
        if diagnostic.contains("transcript not found") { return .missing }
        return .unavailable
    }

    /// Flatten persisted metadata to `[String: String]`, keeping only
    /// `.string(...)` entries. Mirrors the existing
    /// `WorkspaceLayoutExecutor.stringMetadata` helper: the registry
    /// contract is string-valued (`terminal_type`, `claude.session_id`)
    /// and the metadata store rejects non-string writes for these
    /// reserved keys at the boundary, so silently dropping any non-string
    /// value here is consistent with the executor's restore path.
    static func stringValues(from metadata: [String: PersistedJSONValue]?) -> [String: String] {
        guard let metadata else { return [:] }
        var out: [String: String] = [:]
        for (key, value) in metadata {
            if case .string(let s) = value {
                out[key] = s
            }
        }
        return out
    }

    /// Schedule deferred submission of `ResumeAction`s for terminal panels
    /// resolved via `pendingRestartPlans`. The dispatch runs on the main
    /// actor after `SessionPersistencePolicy.agentRestartDelay` so Ghostty
    /// surfaces have time to initialise.
    ///
    /// Submission goes through `TerminalSurface.sendSubmitFormText`.
    /// Ghostty's text-input path (`sendText` → `ghostty_surface_text`)
    /// wraps every call in bracketed-paste markers (`ESC[200~…ESC[201~`).
    /// Bracketed paste is intentionally designed so embedded `\n`/`\r`
    /// inside the paste do not auto-execute — zsh ZLE and bash readline
    /// only execute when a *real* Return arrives outside the paste. So a
    /// raw `sendText("<cmd>\n")` types the command but leaves it sitting
    /// at the prompt, which is exactly the regression the operator
    /// observed. `sendSubmitFormText` types the trimmed text via paste
    /// and then dispatches a synthetic Return key — and, critically,
    /// defers the Return until the pending-text queue actually flushes
    /// on surface attach, so the boot-time race where `view.window` is
    /// still nil at the 2.5s mark (and `sendKey` silently drops) no
    /// longer hides the submission.
    ///
    /// Panel ids are stable across restart, so the live panel id equals the
    /// snapshot panel id resolved in `pendingRestartPlans`.
    ///
    /// C11-468: planning waits for this launch's audit classification, never
    /// for a scrape it does not need. Panels whose decision depends on a
    /// scrape wait for that kind's scrape alone and resume only if untouched.
    private func scheduleAgentRestart(
        from snapshot: SessionWorkspaceSnapshot,
        registry: ConversationStrategyRegistry
    ) {
        guard SessionPersistencePolicy.agentRestartOnRestoreEnabled else { return }
        let restoredAt = DispatchTime.now()
        Task { @MainActor [weak self] in
            let classification = await StartupConversationAudit.shared.awaitClassification()
            let conversations = await ConversationStore.shared.snapshot()
            guard let self else { return }
            let plan = self.restartPlan(
                from: snapshot,
                registry: registry,
                mode: classification.mode,
                conversations: conversations,
                awaitingScrape: Set(classification.scrapeKindBySurface.keys)
            )
            self.dispatchRestartCommands(
                plan.commands,
                firstAt: max(restoredAt + SessionPersistencePolicy.agentRestartDelay, .now()),
                idleShellRequired: false,
                launchScoped: true
            )

            let awaitingByKind = Dictionary(grouping: plan.awaitingScrape) {
                classification.scrapeKindBySurface[$0.uuidString] ?? ""
            }
            for (kind, panelIds) in awaitingByKind {
                guard let scrape = classification.scrapes[kind] else { continue }
                Task { @MainActor [weak self] in
                    let result = await scrape.value
                    let conversations = await ConversationStore.shared.snapshot()
                    self?.resumeAfterStartupScrape(
                        panelIds: panelIds,
                        snapshot: snapshot,
                        registry: registry,
                        mode: classification.mode,
                        conversations: conversations,
                        scrape: result.outcome,
                        firstAt: max(restoredAt + SessionPersistencePolicy.agentRestartDelay, .now())
                    )
                }
            }
        }
    }

    /// Decide the panels a startup scrape was resolving. A command reaches
    /// only an untouched panel; anything else is one specific skip.
    func resumeAfterStartupScrape(
        panelIds: [UUID],
        snapshot: SessionWorkspaceSnapshot,
        registry: ConversationStrategyRegistry,
        mode: ResumeRecoveryMode,
        conversations: [String: PanelConversations],
        scrape: StartupConversationAudit.ScrapeOutcome,
        firstAt: DispatchTime
    ) {
        let panelsById = Dictionary(
            snapshot.panels.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var commands: [RestartCommand] = []
        for panelId in panelIds {
            guard launchResumeOutcomes[panelId] == .awaitingScrape else { continue }
            let ref = conversations[panelId.uuidString]?.active
            // C11H-98: a live agent is kept before any decision.
            if let agentKind = hcLiveAgentKind(panelId: panelId) {
                keepLiveAgent(panelId: panelId, agentKind: agentKind, conversation: ref, stage: "scrape")
                continue
            }
            let kind = ref?.kind
                ?? panelsById[panelId]?.surfaceConversations?.active?.kind
                ?? Self.stringValues(from: panelsById[panelId]?.metadata)[PanelMetadataKeyName.terminalType]
                ?? ""
            var decision: ResumeDecision = ref.map {
                Self.resumeDecision(for: $0, registry: registry, mode: mode)
            } ?? .skip(code: .conversationUnavailable, reason: "no active conversation in restore store")
            if case .skip(let code, let reason) = decision, case .failed(let failure) = scrape {
                decision = .skip(code: code, reason: "\(reason); \(failure)")
            }
            if case .command = decision, !isUntouchedShell(panelId) {
                decision = .skip(
                    code: .panelInUse,
                    reason: "panel was used before its startup scrape finished"
                )
            }
            recordLaunchResumeDecision(
                panelId: panelId,
                kind: kind,
                conversationId: ref?.id,
                mode: mode,
                decision: decision
            )
            guard case .command(let command) = decision, let ref else { continue }
            commands.append((
                panelId: panelId,
                action: .typeCommand(text: command.text, submitWithReturn: command.submitWithReturn),
                conversation: ref
            ))
        }
        dispatchRestartCommands(commands, firstAt: firstAt, idleShellRequired: true, launchScoped: true)
    }

    /// C11-156: stagger the resumes so N agents don't all boot in the same
    /// main-queue turn and fire their SessionStart hooks at once (the
    /// mass-resume thundering herd that beachballs the app). Each agent
    /// resumes one `agentRestartStagger` after the previous.
    func dispatchRestartCommands(
        _ commands: [RestartCommand],
        firstAt: DispatchTime,
        idleShellRequired: Bool,
        launchScoped: Bool
    ) {
        let stagger = SessionPersistencePolicy.agentRestartStagger
        for (index, plan) in commands.enumerated() {
            DispatchQueue.main.asyncAfter(
                deadline: firstAt + Double(index) * stagger
            ) { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.submitResume(plan, idleShellRequired: idleShellRequired, launchScoped: launchScoped)
                }
            }
        }
    }

    /// The one submission point for a resume decided this launch, rechecked
    /// at the moment of typing: another live c11 panel already running the
    /// conversation, a panel this launch already resumed, or a panel someone
    /// has used since launch each turn the command into a skip.
    ///
    /// C11H-38: a resume decided at launch (`launchScoped`) goes through the
    /// ask gate first, which parks it while the operator is choosing and drops
    /// it after Not now. A manual resume, or a recovery that began after the
    /// launch window, is never parked.
    func submitResume(_ plan: RestartCommand, idleShellRequired: Bool, launchScoped: Bool = false,
                      gate: LaunchResumeGate = .shared) async {
        let panelID = plan.panelId
        guard resumeSubmissionsInFlight.insert(panelID).inserted else { return }
        defer { resumeSubmissionsInFlight.remove(panelID) }
        await gate.submit(
            panelID: plan.panelId, workspaceTitle: title,
            panelTitle: panels[plan.panelId]?.displayTitle ?? plan.panelId.uuidString,
            launchScoped: launchScoped,
            dropped: {
                // C11H-196: Not now (or left out of a subset) is a choice: the
                // record says so and keeps Resume conversation.
                MainActor.assumeIsolated {
                    guard let (workspace, panel) = HCRestoreProgress.shared.locate(panelID) else { return }
                    panel.pendingHCConversationRecovery = nil
                    workspace.noteHostEndNotResumed(panelID, reason: String(localized: "hc.hostEnd.declined",
                        defaultValue: "you chose not to resume it at launch."), failed: false)
                }
            }
        ) { [weak self] in
            // C11H-272: only a resume someone asked for may take a live shell.
            await self?.performResume(plan, idleShellRequired: idleShellRequired, liveShell: !launchScoped)
        }
        // C11H-196: typed, refused or parked by Ask: its queue slot is free.
        HCHostEndResumeQueue.shared.finished(panelID: plan.panelId)
    }

    private func performResume(_ plan: RestartCommand, idleShellRequired: Bool, liveShell: Bool) async {
        let conversationsBySurface = await ConversationStore.shared.snapshot()
        guard conversationsBySurface[plan.panelId.uuidString]?.active == plan.conversation else {
            // C11H-203: final, like every other outcome; a plan left standing
            // would be retried on every inventory revision.
            if let panel = panels[plan.panelId] as? TerminalPanel,
               panel.pendingHCConversationRecovery?.plan.conversation == plan.conversation {
                panel.pendingHCConversationRecovery = nil
            }
            noteHostEndNotResumed(plan.panelId, reason: String(localized: "hc.hostEnd.conversationChanged",
                defaultValue: "another conversation took this panel before it was resumed."))
            return
        }
        // C11H-98: never type into a terminal whose agent is still running.
        if let agentKind = hcLiveAgentKind(panelId: plan.panelId) {
            keepLiveAgent(panelId: plan.panelId, agentKind: agentKind, conversation: plan.conversation, stage: "submit")
            noteHostEndNotResumed(plan.panelId, reason: Self.liveAgentRefusal(agentKind),
                                  phase: { .kept(reason: $0) })
            return
        }
        let liveWriterSurfaceIds = AppDelegate.shared?.liveAttributedAgentSurfaceIds(
            matching: plan.conversation,
            excluding: plan.panelId,
            conversationsBySurface: conversationsBySurface
        ) ?? []
        var action = Self.resumeActionBeforeSubmission(
            plan.action,
            conversation: plan.conversation,
            targetSurfaceId: plan.panelId,
            conversationsBySurface: conversationsBySurface,
            liveAttributedAgentSurfaceIds: liveWriterSurfaceIds
        )
        if case .typeCommand = action,
           let reason = resumeSubmissionRefusal(plan.panelId, idleShellRequired: idleShellRequired,
                                                liveShell: liveShell) {
            action = .skip(reason: reason)
        }
        await executeResumeAction(action, on: plan.panelId, liveShell: liveShell)
    }

    /// One `c11 conversation resume` target (C11-468). C11H-98: a terminal hc
    /// reports running with an agent in front is kept before any decision,
    /// whatever its stored ref says (missing, unknown, unverified or valid). A
    /// real attempt records the keep and its `conversation.resume.refused`
    /// (stage `cli`, deduplicated); a dry run only reports it. Otherwise the
    /// shared decision, the submission guards, and `schedule` for a command.
    func conversationResumeTarget(
        panelId: UUID,
        conversation ref: ConversationRef?,
        registry: ConversationStrategyRegistry,
        mode: ResumeRecoveryMode,
        transcriptEvidence: ResumeTranscriptEvidence?,
        dryRun: Bool,
        conversationsBySurface: [String: PanelConversations],
        liveWriters: (ConversationRef) -> Set<UUID>,
        schedule: (RestartCommand) -> Void
    ) -> [String: Any] {
        var row: [String: Any] = [
            "panel_id": panelId.uuidString,
            "workspace_id": id.uuidString,
            "kind": ref?.kind ?? NSNull(),
            "conversation_id": ref?.id ?? NSNull(),
        ]
        if let agentKind = hcLiveAgentKind(panelId: panelId) {
            row["outcome"] = "kept"
            row["agent_kind"] = agentKind
            row["skip_code"] = NSNull()
            row["reason"] = Self.liveAgentRefusal(agentKind)
            if !dryRun {
                keepLiveAgent(panelId: panelId, agentKind: agentKind, conversation: ref, stage: "cli")
            }
            return row
        }
        // C11H-196: a panel whose terminal ended with the host and was not
        // resumed takes the banner's Resume conversation route: a fresh
        // terminal through the staggered queue, then the guarded submit.
        if let panel = panels[panelId] as? TerminalPanel, let status = panel.hcHostEnd, status.offersResume {
            row["conversation_id"] = status.conversation?.id ?? NSNull()
            row["kind"] = status.conversation?.kind ?? NSNull()
            if dryRun {
                row["outcome"] = "would_resume"
            } else if let refusal = resumeHostEndedConversation(panelId: panelId) {
                row["outcome"] = "refused"
                row["skip_code"] = ResumeSkipCode.panelInUse.rawValue
                row["reason"] = refusal
            } else {
                row["outcome"] = "scheduled"
            }
            return row
        }
        let decision: ResumeDecision = ref.map {
            Self.resumeDecision(for: $0, registry: registry, mode: mode, transcriptEvidence: transcriptEvidence)
        } ?? .skip(code: .conversationUnavailable, reason: "no active conversation in the store")
        switch decision {
        case .skip(let code, let reason):
            row["outcome"] = "skipped"
            row["skip_code"] = code.rawValue
            row["reason"] = reason
        case .command(let command):
            row["command"] = command.text
            let refusal: String?
            if let guardReason = resumeSubmissionRefusal(panelId, liveShell: true) {
                refusal = guardReason
            } else if let ref, case .skip(let reason) = Self.resumeActionBeforeSubmission(
                .typeCommand(text: command.text, submitWithReturn: command.submitWithReturn),
                conversation: ref,
                targetSurfaceId: panelId,
                conversationsBySurface: conversationsBySurface,
                liveAttributedAgentSurfaceIds: liveWriters(ref)
            ) {
                refusal = reason
            } else {
                refusal = nil
            }
            if let refusal {
                row["outcome"] = "refused"
                row["skip_code"] = ResumeSkipCode.panelInUse.rawValue
                row["reason"] = refusal
            } else if dryRun {
                row["outcome"] = "would_resume"
            } else if let ref {
                // Typed after the stagger, through the guarded submission,
                // which can still refuse; the launch outcome records it.
                row["outcome"] = "scheduled"
                recordLaunchResumeDecision(panelId: panelId, kind: ref.kind, conversationId: ref.id,
                                           mode: mode, decision: decision)
                schedule((panelId: panelId,
                          action: .typeCommand(text: command.text, submitWithReturn: command.submitWithReturn),
                          conversation: ref))
            }
        }
        return row
    }

    /// Used by the CLI preview and the final submission. A persistent panel's
    /// eligibility belongs to its replacement terminal, not the app launch;
    /// `liveShell` (a resume someone asked for, never a launch-time one) also
    /// admits the live shell an agent left (C11H-272).
    func resumeSubmissionRefusal(_ panelId: UUID, idleShellRequired: Bool = true, liveShell: Bool = false) -> String? {
        if let agentKind = hcLiveAgentKind(panelId: panelId) {
            return Self.liveAgentRefusal(agentKind)
        }
        if let panel = panels[panelId] as? TerminalPanel, panel.hcIdentity?.persistence == .persistent {
            if panel.permitsConversationResume, persistentResumeShellReady(panel) { return nil }
            switch liveShell ? liveShellResumeReadiness(panel) : .notApplicable {
            case .ready: return nil
            case .promptNotEmpty: return Self.promptNotEmptyRefusal
            case .notApplicable:
                return String(localized: "hc.resume.notReady", defaultValue: "The ended session does not have a fresh shell ready for resume.")
            }
        } else if launchResumeOutcomes[panelId] == .resumed {
            return "already resumed this launch"
        } else if !isUntouchedShell(panelId, idleShellRequired: idleShellRequired) {
            return "panel was used before its resume was typed"
        }
        return nil
    }

    /// Execute a `ResumeAction` against a live terminal panel. Logs `.skip`
    /// reasons for diagnostic visibility and records the launch outcome.
    /// Main-actor; called from restore dispatch and `c11 conversation resume`.
    func executeResumeAction(_ action: ResumeAction, on panelId: UUID, liveShell: Bool = false) async {
        switch action {
        case .typeCommand(let text, let submit):
            guard let terminalPanel = self.panels[panelId] as? TerminalPanel else { return }
            // C11H-272: the live shell an agent left, when the replacement
            // route does not admit this panel. Its prompt epoch is the attempt.
            let liveShellEpoch: Date? = {
                guard liveShell, !(terminalPanel.permitsConversationResume && persistentResumeShellReady(terminalPanel)),
                      case .ready(let epoch) = liveShellResumeReadiness(terminalPanel) else { return nil }
                return epoch
            }()
            guard terminalPanel.permitsConversationResume || liveShellEpoch != nil else {
                launchResumeOutcomes[panelId] = .skipped(code: .panelInUse, reason: String(
                    localized: "conversation.resume.terminalNotReplaced",
                    defaultValue: "The terminal is still running or reconnecting."
                ))
                return
            }
            if terminalPanel.hcIdentity?.persistence == .persistent {
                guard let runtime = terminalPanel.hcSession, let attachment = runtime.attachment else { return }
                let guardCurrent: @MainActor @Sendable () -> Bool = { [weak self, weak terminalPanel, weak runtime] in
                    guard let self, let terminalPanel, let runtime,
                          self.panels[panelId] as? TerminalPanel === terminalPanel,
                          terminalPanel.hcSession === runtime,
                          runtime.attachment === attachment,
                          HCSessionEnd.coordinator?.isEndPending(panelID: panelId) != true else { return false }
                    if let liveShellEpoch {
                        return self.liveShellResumeReadiness(terminalPanel) == .ready(epoch: liveShellEpoch)
                    }
                    return terminalPanel.permitsConversationResume && self.persistentResumeShellReady(terminalPanel)
                }
                let outcome = await terminalPanel.surface.submitHCConversationResume(text: text, submitReturn: submit,
                    runtime: runtime, attachment: attachment, attemptEpoch: liveShellEpoch, permitsResume: guardCurrent)
                switch outcome {
                case .written, .uncertain:
                    // One resume per empty prompt, typed or possibly typed: the
                    // prompt it consumed, the same epoch the attempt latch holds.
                    if let liveShellEpoch { panelLiveShellResumePrompt[panelId] = liveShellEpoch }
                case .refused: break
                }
                switch outcome {
                case .written(let receipt):
                    launchResumeOutcomes[panelId] = .resumed
                    // C11-586: the conversation is back in its panel; so is the mailbox identity kept for it.
                    ConversationStore.returnMailboxIdentityAfterTypedResume(panelID: panelId)
                    terminalPanel.pendingHCConversationRecovery = nil
                    updateHostEnd(panelId: panelId, phase: .resumed)
                    EventEmitter.shared.emitPanelInputSent(workspace: id, surface: panelId,
                        callerPanelId: nil, callerTitle: nil, targetTitle: terminalPanel.displayTitle,
                        kind: "resume", text: text, submitted: receipt.returnWritten)
                case .uncertain:
                    // `submitInput` already latched the runtime's input fault and
                    // recorded the interruption for the panel. Never replay a
                    // resume whose command or Return may have arrived.
                    launchResumeOutcomes[panelId] = .skipped(code: .panelInUse,
                        reason: String(localized: "hc.resume.interrupted", defaultValue: "Resume input was interrupted and will not be sent again."))
                    terminalPanel.pendingHCConversationRecovery = nil
                    noteHostEndNotResumed(panelId, reason: String(localized: "hc.hostEnd.interrupted",
                        defaultValue: "typing the resume was interrupted, so it was not sent again."), phase: { .interrupted(reason: $0) })
                case .refused(let reason):
                    launchResumeOutcomes[panelId] = .skipped(code: .panelInUse,
                        reason: String(format: String(localized: "hc.resume.refused", defaultValue: "Resume input was refused: %@"), reason.rawValue))
                    noteHostEndNotResumed(panelId, reason: String(format: String(localized: "hc.hostEnd.refused",
                        defaultValue: "the terminal refused the resume (%@)."), reason.rawValue))
                }
                return
            }
            launchResumeOutcomes[panelId] = .resumed
            ConversationStore.returnMailboxIdentityAfterTypedResume(panelID: panelId)  // C11-586
            if submit {
                // Use the deferred-Return submission path (see
                // scheduleAgentRestart's doc comment): sendSubmitFormText
                // queues the Return until the pending-text flush on surface
                // attach, so the 2.5s boot-time race where view.window is
                // still nil no longer silently drops the submission.
                terminalPanel.surface.sendSubmitFormText(text)
            } else {
                terminalPanel.surface.sendText(text)
            }
            // C11-568: the agent this resumes lost its background work with
            // the previous process; tell it once, by mail, at its next idle.
            AppDelegate.shared?.sendRelaunchNoticeIfNeeded(workspaceId: id, panelId: panelId)
        case .skip(let reason):
            if launchResumeOutcomes[panelId] != .resumed {
                launchResumeOutcomes[panelId] = .skipped(code: .panelInUse, reason: reason)
            }
            // A refusal while the plan still stands (the fresh shell's prompt
            // was not idle at typing time) is retried at its next idle prompt;
            // only a resume that will not be typed is a failure.
            if (panels[panelId] as? TerminalPanel)?.pendingHCConversationRecovery == nil {
                noteHostEndNotResumed(panelId, reason: reason)
            }
            #if DEBUG
            dlog("conversation.resume.skipped panel=\(panelId.uuidString.prefix(8)) reason=\(reason)")
            #endif
        }
    }

    /// This guard belongs to the new shell's lifetime. Old keystrokes and the
    /// dead agent's commandRunning state cannot establish a new draft.
    private func persistentResumeShellReady(_ panel: TerminalPanel) -> Bool {
        guard let pending = panel.pendingHCConversationRecovery, pending.admitted,
              panel.surface.lastOperatorKeyAt == pending.operatorKeyAt,
              panelShellActivityStates[panel.id] == .promptIdle else { return false }
        return true
    }

    /// C11H-272: the agent in a persistent panel ended and its shell lives
    /// (killed, crashed, or quit). It is the same terminal, not a replacement,
    /// so the replacement route never admits it. This route does when hc names
    /// the shell itself in front, the shell reports an idle prompt, no key
    /// reached it since its last empty prompt (C11H-196's rule), and no resume
    /// was typed at that prompt. `epoch` (the last empty prompt) makes each
    /// prompt take one resume. Every prompt report counts, an empty Return or
    /// Ctrl-C included: the shells send each one and the socket passes a
    /// repeated prompt through (`TerminalController.ShellActivityPublish`).
    enum LiveShellResumeReadiness: Equatable {
        /// Not a live shell in front: the replacement route's answer stands.
        case notApplicable
        case ready(epoch: Date)
        /// The shell is in front, but its prompt may hold typed text.
        case promptNotEmpty
    }

    static func liveShellResumeReadiness(
        foregroundKind: String?,
        shellState: PanelShellActivityState?,
        lastOperatorKeyAt: Date?,
        lastEmptyPrompt: Date?,
        resumedPrompt: Date?
    ) -> LiveShellResumeReadiness {
        guard foregroundKind == "shell" else { return .notApplicable }
        guard shellState == .promptIdle, let lastEmptyPrompt,
              (lastOperatorKeyAt ?? .distantPast) <= lastEmptyPrompt,
              (resumedPrompt ?? .distantPast) < lastEmptyPrompt else { return .promptNotEmpty }
        return .ready(epoch: lastEmptyPrompt)
    }

    /// The program hc reports in front of this panel's terminal, classified
    /// like a local scan (`shell`, an agent kind, `unknown`). Nil without a
    /// running record.
    func hcForegroundKind(panelId: UUID) -> String? {
        if hcRemoteAgentOwnsTerminal[panelId] != nil {
            return HCRemoteStatus.classification(hcRemoteForeground[panelId])
        }
        guard let runtime = (panels[panelId] as? TerminalPanel)?.hcSession,
              case .live(let record) = runtime.lifecycle, record.state == .running else { return nil }
        return HCRemoteStatus.classification(record.foreground)
    }

    /// The live-shell route for a persistent panel with no replacement
    /// recovery pending (a pending one keeps its own queue and guards).
    func liveShellResumeReadiness(_ panel: TerminalPanel) -> LiveShellResumeReadiness {
        guard panel.hcIdentity?.persistence == .persistent, panel.pendingHCConversationRecovery == nil,
              let runtime = panel.hcSession, case .live = runtime.lifecycle,
              HCSessionEnd.coordinator?.isEndPending(panelID: panel.id) != true else { return .notApplicable }
        return Self.liveShellResumeReadiness(
            foregroundKind: hcForegroundKind(panelId: panel.id),
            shellState: panelShellActivityStates[panel.id],
            lastOperatorKeyAt: panel.surface.lastOperatorKeyAt,
            lastEmptyPrompt: lastEmptyPromptAt(panel.id),
            resumedPrompt: panelLiveShellResumePrompt[panel.id])
    }

    /// The latest moment the shell's prompt was reported empty: its last
    /// state edge (into the idle prompt while it is idle) or a repeated idle
    /// report (an empty Return or Ctrl-C).
    private func lastEmptyPromptAt(_ panelId: UUID) -> Date? {
        let edge = panelShellEdgeAt[panelId], report = panelPromptIdleReportAt[panelId]
        guard edge != nil || report != nil else { return nil }
        return max(edge ?? .distantPast, report ?? .distantPast)
    }

    private static var promptNotEmptyRefusal: String {
        String(localized: "hc.hostEnd.promptNotEmpty",
               defaultValue: "The terminal may have something typed at its prompt. Press Return on an empty prompt (or run a command), then resume.")
    }

    func observePersistentRecovery(_ panel: TerminalPanel) {
        guard let runtime = panel.hcSession else { return }
        // C11H-238: a bound port is its own trigger. The lifecycle no longer
        // republishes on every inventory revision, which used to retry a
        // resume that found no attachment yet.
        let changes = runtime.$lifecycle.map { _ in () }
            .merge(with: runtime.$boundGeneration.dropFirst().removeDuplicates().map { _ in () })
        hcResumeSubscriptions[panel.id] = changes.sink { [weak self, weak panel, weak runtime] _ in
            // @Published delivers in willSet; inspect the committed runtime
            // on the next main turn, including its exact native attachment.
            Task { @MainActor in
                guard let self, let panel, let runtime,
                      self.panels[panel.id] as? TerminalPanel === panel,
                      panel.hcSession === runtime else { return }
                if case .ended = runtime.lifecycle { self.noteTerminalEnded(panelId: panel.id) }
                self.noteHCLocalStatus(panel)
                self.noteHCLocalMailbox(panel)
                self.persistentLifecycleChanged(panel)
            }
        }
    }

    /// C11H-321: an ended terminal runs nothing, so a lifecycle restored from
    /// the last session (or last seen before the end) goes with it. A panel
    /// whose terminal ended at a reboot and was not resumed has no tty for
    /// the sweep to visit and would otherwise keep drawing working.
    private func noteTerminalEnded(panelId: UUID) {
        PanelLivenessDeriver.onTerminalEnded(surfaceId: panelId, workspaceId: id) { [weak self] mirrored in
            self?.setAgentCold(false, forSurface: panelId)
            self?.setDerivedActivity(mirrored, forSurface: panelId)
        }
    }

    /// C11H-323: hc's status for the agent in front of a local terminal is the
    /// panel's lifecycle where nothing newer speaks for it
    /// (`PanelLivenessDeriver.onHCStatus`). After a relaunch it is the
    /// survivor's real read: the agent's own last report, which hc kept while
    /// c11 was down. Reconnecting keeps the last phase; an end is
    /// `noteTerminalEnded`'s. The deriver judges the raw word and hc's time
    /// against the journal whenever it uses them, so a Codex whose own signal
    /// ended a turn after hc's `working` was stamped is not working, whichever
    /// of hc's record and the journal row arrives first (C11H-123).
    func noteHCLocalStatus(_ panel: TerminalPanel) {
        guard let runtime = panel.hcSession, hcRemoteStatusBindings[panel.id] == nil, panel.hcRemoteTarget == nil,
              case .live(let record) = runtime.lifecycle, record.machineName == nil else { return }
        let word = HCLiveAgent.kind(record) == nil ? nil : record.status.map {
            PanelLivenessDeriver.HCStatusWord(status: $0, stampMs: record.statusTimestampMilliseconds)
        }
        let panelId = panel.id
        PanelLivenessDeriver.onHCStatus(surfaceId: panelId, workspaceId: id, word: word) { [weak self] mirrored in
            self?.setAgentCold(false, forSurface: panelId)
            self?.setDerivedActivity(mirrored, forSurface: panelId)
        }
    }

    /// C11H-117: the doorbell for an agent in a local hc terminal. A relaunch
    /// restores the panel with no SessionStart and no turn edge, so the
    /// doorbell knows neither the agent's process nor its tty, and an agent
    /// idle through it reports nothing new: mail is held as
    /// `agent_not_foreground` forever. hc still reports the terminal. When an
    /// agent is in front, its process and tty are relearned from hc's record
    /// under the kernel's own checks (hc alone never authorizes typing here),
    /// and hc's status is a turn edge, the first one after a relaunch
    /// included. Either change re-runs the ring decision for the panel's
    /// queue once; working or blocked holds it. Remote terminals follow their
    /// own core (`noteHCRemoteMailbox`).
    func noteHCLocalMailbox(_ panel: TerminalPanel) {
        var record: HCTerminalRecord?
        if let runtime = panel.hcSession, case .live(let live) = runtime.lifecycle { record = live }
        noteHCLocalMailbox(panelId: panel.id, record: record)
    }

    /// One hc report for a local terminal panel (nil: not live).
    ///
    /// C11H-238: the kernel probes behind ownership (`sysctl`, `stat`, and
    /// `open` plus `tcgetattr` on the tty) run off main, and only when what
    /// they answer for changed: hc's foreground pid, the tty, or the agent
    /// process the doorbell holds (pid and start time). A probe that found no
    /// owner is repeated on a short backoff. The ring itself still checks
    /// the live kernel before typing (`mailboxAgentOwnsTerminal`), so this
    /// cache never authorizes input.
    func noteHCLocalMailbox(panelId: UUID, record: HCTerminalRecord?) {
        guard let panel = panels[panelId] as? TerminalPanel,
              hcRemoteStatusBindings[panelId] == nil, panel.hcRemoteTarget == nil,
              let record, record.machineName == nil, HCLiveAgent.kind(record) != nil else {
            hcLocalMailboxStatus.removeValue(forKey: panelId)
            hcLocalOwnershipPendingSince.removeValue(forKey: panelId)
            hcLocalOwnership.forget(panel: panelId)
            return
        }
        // Ownership can also arrive without a relearn (a hook already named
        // the agent); a waiting claim costs nothing to look at.
        retryCarriedMailboxClaim(surfaceId: panelId)
        if seedHCLocalTurn(panelId: panelId, record: record) {
            flushBufferedMailboxStdin(surfaceId: panelId, trigger: .agentPrompt)
        }
        probeHCLocalOwnership(panelId: panelId, record: record)
    }

    private static let hcLocalOwnershipQueue = DispatchQueue(label: "com.stage11.c11.mailbox-ownership", qos: .utility)

    /// Starts a probe for `record` unless the last one already answers for it.
    private func probeHCLocalOwnership(panelId: UUID, record: HCTerminalRecord, force: Bool = false) {
        let key = HCLocalOwnershipKey(record: record, knownTTY: panelTTYNames[panelId],
                                      process: mailboxStdinState.buffer.agentProcess(surfaceId: panelId))
        guard let generation = hcLocalOwnership.observe(panel: panelId, key: key, record: record,
                                                        now: Date(), force: force) else { return }
        let kernel = mailboxKernel
        let deliver: (HCLocalOwnershipVerdict) -> Void = { [weak self] verdict in
            self?.applyHCLocalOwnership(panelId: panelId, generation: generation, verdict: verdict)
        }
        if let run = hcLocalOwnershipRunForTesting {
            run({ HCLocalOwnershipVerdict.probe(key, kernel: kernel) }, { deliver($0) })
            return
        }
        Self.hcLocalOwnershipQueue.async {
            let verdict = HCLocalOwnershipVerdict.probe(key, kernel: kernel)
            DispatchQueue.main.async { deliver(verdict) }
        }
    }

    /// Main: applies a verdict computed for the newest observation only. An
    /// answer for an older key, or for an agent process the doorbell has
    /// since replaced, is dropped and the current state probed again.
    private func applyHCLocalOwnership(panelId: UUID, generation: UInt64, verdict: HCLocalOwnershipVerdict) {
        guard panels[panelId] is TerminalPanel else { hcLocalOwnership.forget(panel: panelId); return }
        let currentKey: (HCTerminalRecord) -> HCLocalOwnershipKey = { [unowned self] record in
            HCLocalOwnershipKey(record: record, knownTTY: self.panelTTYNames[panelId],
                                process: self.mailboxStdinState.buffer.agentProcess(surfaceId: panelId))
        }
        switch hcLocalOwnership.accept(panel: panelId, generation: generation, currentKey: currentKey) {
        case .dropped:
            return
        case .stale(let record):
            noteHCLocalMailbox(panelId: panelId, record: record)
            return
        case .current(let key, let record):
            let wasConfirmed = hcLocalOwnership.isConfirmed(panel: panelId)
            var owned = verdict.ownsCurrent
            var relearned = false
            if !owned, let candidate = verdict.candidate, let tty = key.relearnTTY {
                panelTTYNames[panelId] = tty
                relearned = mailboxStdinState.buffer.relearnAgentProcess(surfaceId: panelId, process: candidate)
                owned = mailboxStdinState.buffer.agentProcess(surfaceId: panelId) == candidate && verdict.candidateOwns
                #if DEBUG
                dlog("mailbox.hcRelearn panel=\(panelId.uuidString.prefix(8)) pid=\(candidate.pid) tty=\(tty) relearned=\(relearned)")
                #endif
            }
            if let delay = hcLocalOwnership.settle(panel: panelId, key: currentKey(record), owned: owned) {
                let settled = currentKey(record)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.panels[panelId] is TerminalPanel,
                          let again = self.hcLocalOwnership.retryRecord(panel: panelId, key: settled) else { return }
                    self.probeHCLocalOwnership(panelId: panelId, record: again, force: true)
                }
            }
            notePendingOwnership(surfaceId: panelId, owned: owned)
            // Ownership newly confirmed, by a relearn or by the held process
            // passing the check it failed before (its tty left canonical mode):
            // a waiting carried claim and buffered mail get their look now.
            // Nothing else would bring them back: the inventory no longer
            // re-runs this on every revision. The ring checks the kernel again.
            if relearned || (owned && !wasConfirmed) {
                retryCarriedMailboxClaim(surfaceId: panelId)
                flushBufferedMailboxStdin(surfaceId: panelId, trigger: .agentPrompt)
            }
        }
    }

    /// A tty report for a panel: the ownership probe answers for the tty, so
    /// a new one for a local hc agent is probed now rather than at hc's next
    /// change.
    func noteReportedTTY(panelId: UUID, ttyName: String) {
        let previous = panelTTYNames[panelId]
        panelTTYNames[panelId] = ttyName
        guard previous != ttyName, let panel = panels[panelId] as? TerminalPanel, panel.hcSession != nil else { return }
        noteHCLocalMailbox(panel)
    }

    /// C11H-184: hc reports an agent here that the kernel has not confirmed.
    /// The unconfirmed window starts now; when it ends the ring decision runs
    /// once more, so mail held as unconfirmed reads cannot ring if it still is.
    private func notePendingOwnership(surfaceId: UUID, owned: Bool) {
        guard !owned else { hcLocalOwnershipPendingSince.removeValue(forKey: surfaceId); return }
        guard hcLocalOwnershipPendingSince[surfaceId] == nil else { return }
        let since = Date()
        hcLocalOwnershipPendingSince[surfaceId] = since
        relookAfterOwnershipWindow(surfaceId: surfaceId) { $0.hcLocalOwnershipPendingSince[surfaceId] == since }
    }

    /// Its own timer, not the shared recheck slot, so a later ring cannot cancel it.
    private func relookAfterOwnershipWindow(surfaceId: UUID, stillCurrent: @escaping (Workspace) -> Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.ownershipPendingWindow + 0.5) { [weak self] in
            guard let self, stillCurrent(self), self.mailboxStdinState.buffer.pendingCount(surfaceId: surfaceId) > 0 else { return }
            self.ringMailboxDoorbellIfStillBuffered(surfaceId: surfaceId)
        }
    }

    /// One hc status word for a local terminal, as turn evidence. hc clears
    /// the status time whenever the word changes (`HCInventoryReducer`), so
    /// a change is stamped when c11 first saw it, and hc's own time replaces
    /// that once a report carries it. The same word repeated with no new time
    /// is not new evidence: it never moves the clock again, so a stale word
    /// cannot reopen a turn the agent's hooks or a submit moved since. A new
    /// hc turn number is new evidence even under the same word: one report
    /// can coalesce a short turn (idle, working, idle).
    struct HCLocalStatusEvidence: Equatable {
        let status: String?
        var turn: Int64? = nil
        let firstSeen: Date
        let hcStamp: Date?
        var stamp: Date { hcStamp ?? firstSeen }

        /// The evidence after one report, or nil when it adds nothing.
        static func next(_ prior: HCLocalStatusEvidence?, status: String?, turn: Int64? = nil, hcStamp: Date?,
                         now: Date) -> HCLocalStatusEvidence? {
            guard let prior, prior.status == status, prior.turn == turn else {
                return HCLocalStatusEvidence(status: status, turn: turn, firstSeen: now, hcStamp: hcStamp)
            }
            guard let hcStamp, hcStamp != prior.hcStamp else { return nil }
            return HCLocalStatusEvidence(status: status, turn: turn, firstSeen: prior.firstSeen, hcStamp: hcStamp)
        }
    }

    /// hc's status as a turn edge: idle or done is at its prompt, working or
    /// blocked is mid-turn. The buffer rejects evidence older than the current
    /// turn edge, the latest submit or the agent's attach. True when it
    /// opened the prompt.
    private func seedHCLocalTurn(panelId: UUID, record: HCTerminalRecord) -> Bool {
        let hcStamp = record.statusTimestampMilliseconds.flatMap {
            $0 >= 0 ? Date(timeIntervalSince1970: Double($0) / 1000) : nil
        }
        guard let evidence = HCLocalStatusEvidence.next(hcLocalMailboxStatus[panelId], status: record.status,
                                                        turn: record.turn, hcStamp: hcStamp, now: Date()) else { return false }
        hcLocalMailboxStatus[panelId] = evidence
        guard let atPrompt = HCRemoteMailboxForeground.turnEdge(previous: nil, current: record.status) else { return false }
        // C11H-123: after Codex's own signal ended a turn, hc's working is a
        // hint; only hc's own later time moves the turn (a new report with
        // that time is new evidence and comes back here).
        if CodexTurnAuthority.hcWordIsStale(record.status, hcStampMs: record.statusTimestampMilliseconds,
                                            turnEndMs: CodexTurnAuthority.turnEndMs(mailboxJournalSnapshot(panelId))) {
            return false
        }
        return mailboxStdinState.buffer.noteHCStatusEdge(surfaceId: panelId, atPrompt: atPrompt, at: evidence.stamp) && atPrompt
    }

    /// The agent hc reports in front of a local terminal becomes the
    /// doorbell's owner when the one learned (if any) no longer owns the
    /// terminal. The kernel must agree: a live process whose group is the
    /// foreground group of the terminal's tty (`hcLocalOwnershipVerdict`).
    ///
    /// C11H-184: hc's inventory carries no tty, so the tty is the one agent
    /// recovery read from the terminal's own root process under admission
    /// (`HCAgentRecoveryController`, which runs this again once it has it),
    /// or the panel's shell report, or one a restored snapshot kept (the
    /// kernel check rejects a tty the agent is not on). A tty in hc's record
    /// is the last resort: hc alone never decides which tty is this panel's.
    /// Pure kernel check for the relearn candidate.
    nonisolated static func hcLocalAgentProcess(pid: pid_t, info: MailboxAgentForeground.ProcessTerminalInfo?,
                                                ttyDevice: dev_t?) -> MailboxStdinBuffer.AgentProcess? {
        guard let info, !info.isZombie, info.startTime > 0, info.processGroup > 0,
              info.processGroup == info.terminalForegroundGroup,
              let ttyDevice, info.terminalDevice == ttyDevice else { return nil }
        return .init(pid: pid, startTime: info.startTime)
    }

    private func persistentLifecycleChanged(_ panel: TerminalPanel) {
        guard SessionPersistencePolicy.agentRestartOnRestoreEnabled,
              !ConversationStorePolicy.isDisabled,
              !panel.retainsAfterEndAllSessions,
              StartupConversationAudit.shared.mode != .noResume,
              HCSessionEnd.coordinator?.isEndPending(panelID: panel.id) != true,
              let runtime = panel.hcSession else { return }
        // C11H-38: the first resolved lifecycle of a terminal the launch
        // restored is its startup resolution; carry that into the recovery.
        let isResolved: Bool
        switch runtime.lifecycle {
        case .live, .ended: isResolved = true
        case .new, .unresolved: isResolved = false
        }
        let startupResolution = launchRestoreMarks.isStartupResolution(panel.id, resolved: isResolved)
        // C11H-98: a terminal hc reports live with an agent in its foreground
        // is never a resume candidate, including a replacement someone started
        // an agent in. At the launch's startup resolution it is reported kept.
        if let agentKind = hcLiveAgentKind(panelId: panel.id) {
            if startupResolution {
                launchRestoreMarks.consume(panel.id)
                keepLiveAgent(panelId: panel.id, agentKind: agentKind, conversation: nil, stage: "hc-restore")
            }
            // C11H-196: an agent someone started in the fresh terminal before
            // the resume was typed: nothing to type; free its turn now.
            if let pending = panel.pendingHCConversationRecovery, panel.hcHostEnd?.endedKey == pending.endedKey {
                panel.pendingHCConversationRecovery = nil
                noteHostEndNotResumed(panel.id, reason: Self.liveAgentRefusal(agentKind), phase: { .kept(reason: $0) })
            }
            return
        }
        if let pending = panel.pendingHCConversationRecovery, panel.permitsConversationResume {
            // C11H-196: the operator used the fresh terminal first, so the
            // resume will never be typed; say so and offer it instead.
            if panel.surface.lastOperatorKeyAt != pending.operatorKeyAt {
                panel.pendingHCConversationRecovery = nil
                noteHostEndNotResumed(panel.id, reason: String(
                    localized: "hc.hostEnd.operatorTyped", defaultValue: "you typed in this panel first."), failed: false)
                return
            }
            guard pending.admitted, persistentResumeShellReady(panel) else { return }
            let launchScoped = pending.launchScoped
            Task { @MainActor [weak self] in
                await self?.submitResume(pending.plan, idleShellRequired: true, launchScoped: launchScoped)
            }
            return
        }
        // The ended terminal this recovery answers to comes from the live
        // `.ended` state or from the end evidence 3A retains on a replacement
        // that startup already started. A keyless proof, a survivor and a
        // brand-new terminal have neither, and never get a resume.
        func endedSource() -> HCRecoveryEndedProof.Source? {
            HCRecoveryEndedProof.source(lifecycle: runtime.lifecycle,
                creation: HCPanelRestoreState.shared.entry(for: panel.id)?.creation)
        }
        // A resolved terminal with no ended source (a survivor) never needs a
        // recovery: its startup mark is spent, so a later end is not scoped.
        if isResolved, endedSource() == nil { launchRestoreMarks.consume(panel.id) }
        guard let started = endedSource(),
              !panel.plannedHCEndedKeys.contains(started.key),
              panel.pendingHCConversationRecovery?.endedKey != started.key,
              hcRecoveryTasks[panel.id] == nil else { return }
        let endedKey = started.key
        let operatorKeyAt = panel.surface.lastOperatorKeyAt
        // C11H-196: one decision per ended terminal. Every outcome below marks
        // the key decided; republished `.ended` snapshots (a fresh evidence id
        // on every inventory revision) find it decided and do nothing.
        // Only an end the host caused gets the banner; an ordinary exit closes
        // its panel as before.
        let endEvidence = Self.hostEndEvidence(lifecycle: runtime.lifecycle,
            creation: HCPanelRestoreState.shared.entry(for: panel.id)?.creation)
        let hostReason = endEvidence?.hcReason
        if HCRestoreLifecycleProjection.isHostEnd(hostReason), panel.hcHostEnd?.endedKey != endedKey {
            panel.hcHostEnd = HCHostEndStatus(endedKey: endedKey,
                cause: hostEndCause(reason: hostReason, startupResolution: startupResolution,
                    endedAt: endEvidence?.endedAt),
                phase: .deciding, conversation: nil)
        }
        // C11H-232: an outside signal the child-exit path did not decide (no
        // attachment started it, or the end was found at launch) is classified
        // below, once the conversation store answers.
        let outsideSignal = panel.hcRemoteTarget == nil ? endEvidence.flatMap { HCRestoreLifecycleProjection.outsideSignal($0) } : nil
        hcRecoveryTasks[panel.id] = Task { @MainActor [weak self, weak panel, weak runtime] in
            guard let self, let panel, let runtime else { return }
            defer { self.hcRecoveryTasks.removeValue(forKey: panel.id) }
            let classification = await StartupConversationAudit.shared.awaitClassification()
            guard classification.mode != .noResume else {
                self.decideHostEnd(panel, endedKey: endedKey, phase: .notResumed(reason: String(
                    localized: "hc.hostEnd.noResumePolicy", defaultValue: "c11 was started without resuming agents.")),
                    conversation: nil)
                return
            }
            if let scrape = classification.scrape(forSurface: panel.id.uuidString) { _ = await scrape.value }
            let records = await ConversationStore.shared.snapshot()
            let surfaceID = panel.id.uuidString
            let filesystem = Self.hostEndTranscriptFilesystem()
            let verdicts = await Task.detached(priority: .userInitiated) {
                ConversationStore.crashTranscriptVerdicts(for: records,
                    registry: .v1, filesystem: filesystem, surfaceIds: [surfaceID])
            }.value
            // The runtime may have advanced from `.ended` to a bound
            // replacement while the audit ran. Re-read the same source: only a
            // different ended terminal, or none, abandons this recovery.
            guard !Task.isCancelled, self.panels[panel.id] as? TerminalPanel === panel,
                  panel.hcSession === runtime, let now = endedSource(), now.key == endedKey,
                  !panel.plannedHCEndedKeys.contains(endedKey),
                  HCSessionEnd.coordinator?.isEndPending(panelID: panel.id) != true else {
                // An end is published once now: a decision abandoned here is
                // settled, never left "deciding" (nothing would retry it).
                if !Task.isCancelled, let status = panel.hcHostEnd, status.endedKey == endedKey,
                   case .deciding = status.phase, !panel.plannedHCEndedKeys.contains(endedKey) {
                    self.decideHostEnd(panel, endedKey: endedKey, phase: .failed(reason: String(
                        localized: "hc.hostEnd.terminalChanged",
                        defaultValue: "its terminal changed before it could be resumed.")),
                        conversation: records[surfaceID]?.active)
                }
                return
            }
            if outsideSignal != nil, let endEvidence {
                // The inventory can resolve a replacement's live agent while
                // the transcript audit is suspended. Recheck before deciding.
                if let agentKind = self.hcLiveAgentKind(panelId: panel.id) {
                    self.launchRestoreMarks.consume(panel.id)
                    let ref = records[surfaceID]?.active
                    self.keepLiveAgent(panelId: panel.id, agentKind: agentKind, conversation: ref, stage: "hc-recovery")
                    self.decideHostEnd(panel, endedKey: endedKey,
                        phase: .kept(reason: Self.liveAgentRefusal(agentKind)), conversation: ref)
                    return
                }
                // Hidden/startup and child-exit paths use the same surviving
                // session evidence, before any crash audit changes its state.
                if !self.keepPanelAfterOutsideSignal(panelId: panel.id, evidence: endEvidence,
                    lastLive: runtime.lastLiveRecord, found: startupResolution ? "launch" : "hidden") {
                    self.launchRestoreMarks.consume(panel.id)
                    self.decideHostEnd(panel, endedKey: endedKey, phase: .noConversation, conversation: nil)
                }
                return
            }
            // C11H-196 gate B: the launch's real mode. A transcript found on
            // disk resumes, a missing one does not, and a kind that cannot be
            // checked resumes after a clean shutdown only.
            let mode = classification.mode
            await ConversationStore.shared.applyCrashTranscriptVerdicts(verdicts,
                downgradeUnverifiable: mode == .dirty)
            let currentRecords = await ConversationStore.shared.snapshot()
            guard let ref = currentRecords[panel.id.uuidString]?.active else {
                self.launchRestoreMarks.consume(panel.id)
                self.decideHostEnd(panel, endedKey: endedKey, phase: .noConversation, conversation: nil)
                return
            }
            // C11H-98: before the decision, never after it.
            if let agentKind = self.hcLiveAgentKind(panelId: panel.id) {
                self.launchRestoreMarks.consume(panel.id)
                self.keepLiveAgent(panelId: panel.id, agentKind: agentKind, conversation: ref, stage: "hc-recovery")
                self.decideHostEnd(panel, endedKey: endedKey, phase: .kept(reason: Self.liveAgentRefusal(agentKind)),
                                   conversation: ref)
                return
            }
            let decision = Self.resumeDecision(for: ref, registry: .v1, mode: mode)
            // C11H-232: an outside signal's conversation is offered, never
            // typed unasked, wherever its end was found.
            if case .command = decision, let status = panel.hcHostEnd, status.endedKey == endedKey, status.signal != nil {
                self.launchRestoreMarks.consume(panel.id)
                self.decideHostEnd(panel, endedKey: endedKey,
                                   phase: .notResumed(reason: HCHostEndStatus.outsideSignalReason), conversation: ref)
                return
            }
            // C11H-209 (C11H-205 decision 2): a launch resumes on its own only
            // an end it is the first to find. One the previous session found
            // and left (agent restart off, a no-resume launch) is offered,
            // never typed unasked. A skip keeps its own reason below.
            if case .command = decision, panel.hcEndsFoundByPreviousSession.contains(endedKey) {
                self.launchRestoreMarks.consume(panel.id)
                self.decideHostEnd(panel, endedKey: endedKey,
                                   phase: .notResumed(reason: Self.foundByPreviousSessionReason), conversation: ref)
                return
            }
            self.recordLaunchResumeDecision(panelId: panel.id, kind: ref.kind, conversationId: ref.id,
                mode: mode, decision: decision)
            guard case .command(let command) = decision else {
                self.launchRestoreMarks.consume(panel.id)
                let reason: String
                if case .skip(let code, let skipReason) = decision {
                    reason = Self.hostEndSkipReason(code: code, reason: skipReason)
                } else {
                    reason = String(localized: "hc.hostEnd.notResumable", defaultValue: "it cannot be resumed automatically.")
                }
                self.decideHostEnd(panel, endedKey: endedKey, phase: .notResumed(reason: reason), conversation: ref)
                return
            }
            guard !Task.isCancelled else { return }
            guard panel.surface.lastOperatorKeyAt == operatorKeyAt else {
                self.launchRestoreMarks.consume(panel.id)
                self.decideHostEnd(panel, endedKey: endedKey, phase: .notResumed(reason: String(
                    localized: "hc.hostEnd.operatorTyped", defaultValue: "you typed in this panel first.")),
                    conversation: ref)
                return
            }
            // Most recently active first: the conversation's last transcript
            // write, else the panel's last recorded input.
            let activity = [verdicts[surfaceID]?.lastActivity,
                            PanelActivityTracker.shared.lastActivity(for: surfaceID)].compactMap { $0 }.max()
            self.planHostEndResume(panel, runtime: runtime, endedKey: endedKey, command: command, conversation: ref,
                                   operatorKeyAt: operatorKeyAt, launchScoped: startupResolution,
                                   replacementStarted: now.replacementStarted, priority: nil, activity: activity)
        }
    }

    /// C11H-232: the child-exit path asks this before it closes a panel.
    /// A local terminal whose root a signal c11 did not send ended (hc
    /// `exited` with a signal other than SIGINT or SIGQUIT), while the panel
    /// held a live agent conversation, keeps its panel like a host end: the
    /// banner names the signal and offers Resume conversation, and the restore
    /// record (skipped) waits for the operator or `c11 restore run`. Decided
    /// once, never typed unasked: the signal may have been meant. An end the
    /// child-exit path never sees (a hidden restored panel, an end found at
    /// launch) is classified by the host-end recovery instead. Returns false,
    /// and the caller closes the panel as before, for every other end: an exit,
    /// the keyboard's stop keys, an end c11 asked for, End All, a remote
    /// terminal, or a shell with no live conversation.
    @discardableResult
    func keepPanelAfterOutsideSignal(panelId: UUID, evidence: HCEndEvidence, lastLive: HCTerminalRecord?,
                                     found: String = "live") -> Bool {
        guard let signal = HCRestoreLifecycleProjection.outsideSignal(evidence), let key = evidence.key,
              let panel = panels[panelId] as? TerminalPanel, let runtime = panel.hcSession,
              runtime.identity.persistence == .persistent, panel.hcRemoteTarget == nil else { return false }
        let conversation = HCOutsideSignalConversation.resolve(panelID: panelId, evidence: evidence,
            conversation: ConversationStorePanelRefCache.shared.snapshot(surfaceId: panelId)?.active,
            journal: JournalCoordinator.shared.snapshot(panelID: panelId))
        let agentKind = conversation?.kind ?? lastLive.flatMap { $0.key == key ? HCLiveAgent.kind($0) : nil }
        func decided(_ kept: Bool) -> Bool {
            HCOutsideSignalEndLog.note(workspaceID: id, panelID: panelId, endedKey: key, signal: signal, kept: kept,
                agent: agentKind, endedAt: evidence.endedAt.map { min($0, Date()) } ?? Date(), found: found)
            return kept
        }
        guard !panel.retainsAfterEndAllSessions,
              HCSessionEnd.coordinator?.isEndPending(panelID: panelId) != true else { return decided(false) }
        // Decided already (a relaunch carried this end's record back, or the
        // host-end recovery classified it first): keep it as it is. A decided
        // end with no record was an ordinary end and closes.
        if panel.hcHostEnd?.endedKey == key { return true }
        guard let conversation else { return decided(false) }
        panel.plannedHCEndedKeys.insert(key)
        launchRestoreMarks.consume(panelId)
        // Deciding (no Resume offered) until the transcript check settles it.
        panel.hcHostEnd = HCHostEndStatus(endedKey: key, cause: Self.outsideSignalCause(evidence, signal: signal),
            phase: .deciding, conversation: conversation)
        checkOutsideSignalTranscript(panel, evidence: evidence, endedKey: key, conversation: conversation)
        return decided(true)
    }

    nonisolated static func outsideSignalCause(_ evidence: HCEndEvidence, signal: Int32) -> HCHostEndStatus.Cause {
        let now = Date()
        return .outsideSignal(at: evidence.endedAt.map { min($0, now) } ?? now, signal: signal)
    }

    /// The transcript check a host end runs before it decides (C11H-196), so
    /// the offered conversation carries the cwd its transcript records: a
    /// SessionStart ref has none, and `claude --resume` finds a session only
    /// from its own project folder. Resume is offered only once it is done
    /// (the record stays deciding until then). A missing transcript marks the
    /// ref, and Resume then says so instead of starting the agent.
    private func checkOutsideSignalTranscript(_ panel: TerminalPanel, evidence: HCEndEvidence, endedKey: HCTerminalKey,
                                              conversation: ConversationRef) {
        let surfaceID = panel.id.uuidString
        let filesystem = Self.hostEndTranscriptFilesystem()
        Task { @MainActor [weak panel] in
            guard let panel else { return }
            let prepared = await ConversationStore.shared.prepareOutsideSignalRecovery(surfaceId: panel.id,
                expected: conversation, evidence: evidence, journal: JournalCoordinator.shared.snapshot(panelID: panel.id))
            guard prepared?.id == conversation.id, prepared?.kind == conversation.kind else {
                if var status = panel.hcHostEnd, status.endedKey == endedKey, case .deciding = status.phase {
                    status.phase = .noConversation
                    status.conversation = nil
                    panel.hcHostEnd = status
                }
                return
            }
            let records = await ConversationStore.shared.snapshot()
            let verdicts = await Task.detached(priority: .userInitiated) {
                ConversationStore.crashTranscriptVerdicts(for: records, registry: .v1, filesystem: filesystem,
                                                          surfaceIds: [surfaceID])
            }.value
            await ConversationStore.shared.applyCrashTranscriptVerdicts(verdicts, downgradeUnverifiable: false)
            let checked = await ConversationStore.shared.snapshot()[surfaceID]?.active
            // Read the record after the last suspension.
            guard var status = panel.hcHostEnd, status.endedKey == endedKey,
                  case .deciding = status.phase, status.conversation?.id == conversation.id else { return }
            if let checked, checked.id == conversation.id, checked.kind == conversation.kind {
                status.conversation = checked
            }
            status.phase = .notResumed(reason: HCHostEndStatus.outsideSignalReason)
            panel.hcHostEnd = status
        }
    }

    /// A planned host-end resume that will not be typed after all.
    func noteHostEndNotResumed(_ panelId: UUID, reason: String, failed: Bool = true,
                                       phase: ((String) -> HCHostEndStatus.Phase)? = nil) {
        guard let panel = panels[panelId] as? TerminalPanel, let status = panel.hcHostEnd else { return }
        switch status.phase {
        case .queued, .starting, .resuming: break
        default: return
        }
        let next = phase?(reason) ?? (failed ? .failed(reason: reason) : .notResumed(reason: reason))
        updateHostEnd(panelId: panelId, phase: next)
        HCHostEndResumeQueue.shared.finished(panelID: panelId)
    }

    /// Where host-end recovery stats transcripts. Test seam; production reads
    /// the real disk (stat, plus a capped head read for the cwd).
    nonisolated(unsafe) static var hostEndTranscriptFilesystem: @Sendable () -> ConversationFilesystem = {
        SessionNameIndexFilesystem(base: DefaultConversationFilesystem())
    }

    /// C11H-209: what the session snapshot keeps of a panel's host-end
    /// recovery. A plan still pending, or a recovery task still running, is
    /// unsettled: the next launch decides that end itself.
    func savedHostEnd(_ panel: TerminalPanel) -> HCSavedHostEnd? {
        let creation = HCPanelRestoreState.shared.entry(for: panel.id)?.creation
        let source = panel.hcSession.flatMap { HCRecoveryEndedProof.source(lifecycle: $0.lifecycle, creation: creation) }
        let identityKey = panel.hcSession?.identity.key
        var relevant = Set([identityKey, source?.key].compactMap { $0 })
        if let record = panel.hcHostEnd { relevant.insert(record.endedKey) }
        var unsettled = Set([panel.pendingHCConversationRecovery?.endedKey].compactMap { $0 })
        if hcRecoveryTasks[panel.id] != nil, let key = source?.key { unsettled.insert(key) }
        // End All ended this panel's session on purpose: never offered again,
        // even when hc had not confirmed the end before the quit.
        let endedOnPurpose: Set<HCTerminalKey> = panel.retainsAfterEndAllSessions
            ? Set([identityKey, source?.key].compactMap { $0 }) : []
        var found = panel.hcEndsFoundByPreviousSession
        if let key = source?.key { found.insert(key) }
        var record = panel.hcHostEnd
        // A shown panel's fresh shell replaced an end this session found and
        // left. The replacement's provenance does not outlive the app, so the
        // next launch could not tell; keep the offer itself.
        if record == nil, let source, source.replacementStarted, endedOnPurpose.isEmpty,
           !panel.plannedHCEndedKeys.contains(source.key), !unsettled.contains(source.key),
           let evidence = creation?.replaces, HCRestoreLifecycleProjection.isHostEnd(evidence.hcReason),
           let conversation = ConversationStorePanelRefCache.shared.snapshot(surfaceId: panel.id)?.active {
            record = HCHostEndStatus(endedKey: source.key,
                cause: hostEndCause(reason: evidence.hcReason, startupResolution: false, endedAt: evidence.endedAt),
                phase: .notResumed(reason: Self.foundByPreviousSessionReason), conversation: conversation)
        }
        return HCSavedHostEnd.capture(decided: panel.plannedHCEndedKeys, record: record, relevant: relevant,
            found: found, unsettled: unsettled, dismissedKey: panel.hcHostEndDismissedKey,
            endedOnPurpose: endedOnPurpose)
    }

    nonisolated static var foundByPreviousSessionReason: String {
        String(localized: "hc.hostEnd.foundByPreviousSession",
               defaultValue: "c11's previous session had already found it ended.")
    }

    /// Record the one decision for this ended key (C11H-196).
    private func decideHostEnd(_ panel: TerminalPanel, endedKey: HCTerminalKey, phase: HCHostEndStatus.Phase,
                               conversation: ConversationRef?) {
        panel.plannedHCEndedKeys.insert(endedKey)
        guard var status = panel.hcHostEnd, status.endedKey == endedKey else { return }
        status.phase = phase
        if let conversation { status.conversation = conversation }
        panel.hcHostEnd = status
    }

    /// Move a decided host end to a later phase (queued, starting, resumed …).
    func updateHostEnd(panelId: UUID, phase: HCHostEndStatus.Phase) {
        guard let panel = panels[panelId] as? TerminalPanel, var status = panel.hcHostEnd else { return }
        guard status.phase != phase else { return }
        status.phase = phase
        panel.hcHostEnd = status
    }

    /// What ended this terminal, and when, in the operator's terms. An end
    /// found at startup was last known live when the previous session saved;
    /// one seen during this session was live a moment ago.
    private func hostEndCause(reason: String?, startupResolution: Bool, endedAt: Date?) -> HCHostEndStatus.Cause {
        let now = Date()
        return HCHostEndStatus.cause(hcReason: reason, observedAt: now, bootedAt: HCHostEndStatus.systemBootTime(),
            lastKnownLive: startupResolution ? HCHostEndStatus.previousSessionSavedAt : now, endedAt: endedAt)
    }

    /// The end this recovery answers: the live `.ended`, or the end a
    /// replacement already started for records.
    nonisolated static func hostEndEvidence(lifecycle: HCLifecycle, creation: HCCreationProvenance?) -> HCEndEvidence? {
        if case .ended(let evidence) = lifecycle { return evidence }
        return creation?.replaces
    }

    /// hc's reason for the end this recovery answers.
    nonisolated static func hostEndReason(lifecycle: HCLifecycle, creation: HCCreationProvenance?) -> String? {
        hostEndEvidence(lifecycle: lifecycle, creation: creation)?.hcReason
    }

    /// Plain-English reason a host-ended conversation was not resumed.
    nonisolated static func hostEndSkipReason(code: ResumeSkipCode, reason: String) -> String {
        switch code {
        case .transcriptMissing:
            return String(localized: "hc.hostEnd.transcriptMissing",
                defaultValue: "no saved conversation was found on disk for this session.")
        case .transcriptUnverified:
            return String(localized: "hc.hostEnd.transcriptUnverified",
                defaultValue: "its saved conversation could not be checked after an unclean shutdown.")
        case .stateNotResumable:
            let lowered = reason.lowercased()
            if lowered.contains("transcript not found") {
                return String(localized: "hc.hostEnd.transcriptMissing",
                    defaultValue: "no saved conversation was found on disk for this session.")
            }
            return String(localized: "hc.hostEnd.stateNotResumable",
                defaultValue: "the conversation had already ended.")
        case .placeholder:
            return String(localized: "hc.hostEnd.placeholder",
                defaultValue: "the agent had not started a conversation yet.")
        case .duplicateOwnership, .ambiguousOwnership:
            return String(localized: "hc.hostEnd.ownership",
                defaultValue: "another panel holds the same conversation.")
        default:
            return reason
        }
    }

    /// C11H-196: a `command` decision. A shown panel whose own start already
    /// made the fresh terminal waits for its prompt; every other panel, shown
    /// or hidden, takes its turn in the app-wide staggered queue, which starts
    /// its fresh terminal (headless when hidden) without showing it.
    private func planHostEndResume(_ panel: TerminalPanel, runtime: HCPanelSession, endedKey: HCTerminalKey,
                                   command: ResumeCommand, conversation ref: ConversationRef, operatorKeyAt: Date?,
                                   launchScoped: Bool, replacementStarted: Bool,
                                   priority: HCHostEndResumeQueue.Priority?, activity: Date? = nil) {
        panel.plannedHCEndedKeys.insert(endedKey)
        panel.pendingHCConversationRecovery = HCPendingConversationRecovery(
            endedKey: endedKey, operatorKeyAt: operatorKeyAt,
            plan: (panel.id, .typeCommand(text: command.text, submitWithReturn: command.submitWithReturn), ref),
            launchScoped: launchScoped, admitted: false)
        launchRestoreMarks.consume(panel.id)
        if var status = panel.hcHostEnd, status.endedKey == endedKey {
            status.conversation = ref
            status.phase = .queued
            panel.hcHostEnd = status
        }
        let panelID = panel.id
        HCRestoreProgress.shared.noteWorkspace(self)
        // A shown panel whose own start already made the fresh terminal still
        // waits its turn; then its idle prompt types the resume (its prompt
        // state belongs to the new shell and is not reset). Every other panel's
        // turn starts its fresh terminal, headless when hidden.
        let shown = replacementStarted || { if case .ended = runtime.lifecycle { return false }; return true }()
            || panel.surface.isShownInRealWindow
        let enqueue: @MainActor (_ shown: Bool) -> Void = { shown in
            HCHostEndResumeQueue.shared.enqueue(panelID: panelID, endedKey: endedKey,
                priority: priority ?? (shown ? .shown : .hidden), activity: activity,
                admit: { try await Workspace.admitHostEndResume(panelID: panelID, endedKey: endedKey) },
                abandon: { reason in Workspace.abandonHostEndResume(panelID: panelID, endedKey: endedKey, reason: reason) })
        }
        // C11H-203: while the operator is asked whether to resume, the fresh
        // terminal waits too. A declined panel stays ended, so its resume is
        // still offered here and after a relaunch; a fresh shell started for
        // it would look like any running terminal once c11 quits.
        if launchScoped, LaunchResumeGate.shared.intercept(panelID: panelID, workspaceTitle: title,
            panelTitle: panel.displayTitle,
            run: { @MainActor in
                guard let (_, current) = HCRestoreProgress.shared.locate(panelID),
                      let pending = current.pendingHCConversationRecovery,
                      pending.endedKey == endedKey, pending.launchScoped else { return }
                // The operator chose it: its submit is not asked again. Shown
                // or not is judged now, when they answered.
                current.pendingHCConversationRecovery?.launchScoped = false
                enqueue(shown || current.surface.isShownInRealWindow
                    || { if case .some(.ended) = current.hcSession?.lifecycle { return false }; return true }())
            },
            dropped: { MainActor.assumeIsolated {
                Workspace.dropDeclinedHostEndResume(panelID: panelID, endedKey: endedKey)
            } }, spaced: false) {
            return
        }
        enqueue(shown)
    }

    /// Not now (or left out of a subset) for a host-end resume that never got
    /// its fresh terminal: the record says so and keeps Resume conversation.
    static func dropDeclinedHostEndResume(panelID: UUID, endedKey: HCTerminalKey) {
        // Only the launch's own plan: an operator's Resume conversation made
        // since answers to them, not to this question.
        guard let (workspace, panel) = HCRestoreProgress.shared.locate(panelID),
              let pending = panel.pendingHCConversationRecovery,
              pending.endedKey == endedKey, pending.launchScoped else { return }
        panel.pendingHCConversationRecovery = nil
        workspace.noteHostEndNotResumed(panelID, reason: String(localized: "hc.hostEnd.declined",
            defaultValue: "you chose not to resume it at launch."), failed: false)
    }

    /// The queue's turn for one panel. The panel is found where it lives now:
    /// a workspace move keeps its place in the queue.
    static func admitHostEndResume(panelID: UUID, endedKey: HCTerminalKey) async throws {
        guard let (workspace, panel) = HCRestoreProgress.shared.locate(panelID), let runtime = panel.hcSession,
              panel.pendingHCConversationRecovery?.endedKey == endedKey else {
            HCHostEndResumeQueue.shared.finished(panelID: panelID)
            return
        }
        panel.pendingHCConversationRecovery?.admitted = true
        // Already replaced (shown, or shown meanwhile): its idle prompt types.
        guard case .ended = runtime.lifecycle else {
            workspace.updateHostEnd(panelId: panelID, phase: .resuming)
            workspace.persistentLifecycleChanged(panel)
            return
        }
        workspace.updateHostEnd(panelId: panelID, phase: .starting)
        workspace.panelShellActivityStates[panelID] = .unknown
        try await panel.surface.startHostEndReplacement()
        guard let (now, current) = HCRestoreProgress.shared.locate(panelID), current === panel,
              panel.pendingHCConversationRecovery?.endedKey == endedKey else { return }
        if case .starting = panel.hcHostEnd?.phase { now.updateHostEnd(panelId: panelID, phase: .resuming) }
        now.persistentLifecycleChanged(panel)
    }

    /// The queue gave up on a panel: its start failed every attempt, or it did
    /// not finish within the slot timeout. With no fresh terminal the plan is
    /// dropped; with one, it stays, so a late idle prompt still resumes it.
    static func abandonHostEndResume(panelID: UUID, endedKey: HCTerminalKey, reason: String) {
        guard let (workspace, panel) = HCRestoreProgress.shared.locate(panelID),
              panel.pendingHCConversationRecovery?.endedKey == endedKey else { return }
        let stalled = reason == HCHostEndResumeQueue.stalledReason
        // A stall keeps the plan: a start still in flight (hc can be slow
        // after a reboot) may finish, and its idle prompt still resumes it.
        // Only a start that failed every attempt drops the plan.
        if !stalled { panel.pendingHCConversationRecovery = nil }
        let text = stalled
            ? String(localized: "hc.hostEnd.stalled", defaultValue: "its fresh terminal did not reach a prompt in time.")
            : String(localized: "hc.hostEnd.replacementFailed", defaultValue: "a fresh terminal could not be started for it.")
        workspace.updateHostEnd(panelId: panelID, phase: .failed(reason: text))
    }

    /// C11H-196: the operator's Resume conversation (the banner button, or
    /// `c11 conversation resume` on an ended panel). Their request is the
    /// consent the automatic path lacked, so the transcript gate is skipped;
    /// a live agent, a placeholder or a shared conversation still refuses.
    @discardableResult
    func resumeHostEndedConversation(panelId: UUID) -> String? {
        guard let panel = panels[panelId] as? TerminalPanel, let runtime = panel.hcSession,
              runtime.identity.persistence == .persistent, let status = panel.hcHostEnd else {
            return String(localized: "hc.hostEnd.notEnded", defaultValue: "This panel has no ended session to resume.")
        }
        if let agentKind = hcLiveAgentKind(panelId: panelId) { return Self.liveAgentRefusal(agentKind) }
        guard !panel.retainsAfterEndAllSessions else {
            return String(localized: "hc.hostEnd.endedOnPurpose", defaultValue: "This session was ended with End All Sessions.")
        }
        if case .interrupted = status.phase {
            return String(localized: "hc.hostEnd.checkFirst",
                defaultValue: "Typing the resume was cut off in this terminal. Check the panel, then start the agent yourself.")
        }
        // A live fresh shell: only an empty prompt takes the resume. A key
        // since the shell's last prompt edge may be a half-typed command.
        if case .live = runtime.lifecycle {
            let lastKey = panel.surface.lastOperatorKeyAt ?? .distantPast
            let lastEmptyPrompt = max(panelShellEdgeAt[panelId] ?? .distantPast,
                                      panelPromptIdleReportAt[panelId] ?? .distantPast)
            guard panelShellActivityStates[panelId] == .promptIdle, lastKey <= lastEmptyPrompt else {
                return String(localized: "hc.hostEnd.promptNotEmpty",
                    defaultValue: "The terminal may have something typed at its prompt. Press Return on an empty prompt (or run a command), then resume.")
            }
        }
        guard let saved = status.conversation ?? ConversationStorePanelRefCache.shared.snapshot(surfaceId: panelId)?.active else {
            return String(localized: "hc.hostEnd.noConversationToResume", defaultValue: "No saved conversation is known for this panel.")
        }
        guard !saved.placeholder, ConversationStrategyRegistry.v1.strategy(forKind: saved.kind)?.isValidId(saved.id) == true else {
            return Self.hostEndSkipReason(code: .placeholder, reason: "")
        }
        if panel.hcHostEndDismissedKey != nil { panel.resetHCHostEndDismissal() }
        // The operator's last key as of this click: any later key cancels it.
        let operatorKeyAt = panel.surface.lastOperatorKeyAt
        updateHostEnd(panelId: panelId, phase: .queued)
        // Bring the saved conversation back as the panel's own, so the guarded
        // submit's ownership check matches what is typed.
        Task { @MainActor [weak self, weak panel, weak runtime] in
            guard let self, let panel, let runtime, self.panels[panelId] as? TerminalPanel === panel else { return }
            guard let ref = await ConversationStore.shared.restoreForOperatorResume(surfaceId: panelId.uuidString, ref: saved) else { return }
            let decision = Self.resumeDecision(for: ref, registry: .v1, mode: .clean)
            self.recordLaunchResumeDecision(panelId: panelId, kind: ref.kind, conversationId: ref.id, mode: .clean,
                                            decision: decision)
            guard case .command(let command) = decision else {
                var reason = String(localized: "hc.hostEnd.notResumable", defaultValue: "it cannot be resumed automatically.")
                if case .skip(let code, let skipReason) = decision { reason = Self.hostEndSkipReason(code: code, reason: skipReason) }
                self.updateHostEnd(panelId: panelId, phase: .notResumed(reason: reason))
                return
            }
            let replacementStarted: Bool
            if case .ended = runtime.lifecycle { replacementStarted = false } else { replacementStarted = true }
            // A fresh shell that is already live counts as replaced: the
            // resume waits for its idle prompt and the operator's draft guard.
            self.panelShellActivityStates[panelId] = replacementStarted
                ? self.panelShellActivityStates[panelId] : .unknown
            self.planHostEndResume(panel, runtime: runtime, endedKey: status.endedKey, command: command,
                                   conversation: ref, operatorKeyAt: operatorKeyAt,
                                   launchScoped: false, replacementStarted: replacementStarted,
                                   priority: .operatorRequest)
        }
        return nil
    }

    private func sessionLayoutSnapshot(from node: ExternalTreeNode) -> SessionWorkspaceLayoutSnapshot {
        switch node {
        case .pane(let pane):
            let panelIds = sessionPanelIDs(for: pane)
            let selectedPanelId = pane.selectedTabId.flatMap(sessionPanelID(forExternalTabIDString:))
            // CMUX-11 Phase 3: capture the bonsplit pane UUID and any
            // PaneMetadataStore values so they survive a restart. Both fields
            // are optional; we only emit them when we can resolve a UUID and
            // a non-empty store. bonsplit's `PaneID.description` is
            // `UUID.uuidString`, so a parse failure here means the external
            // contract has drifted — log so the regression is visible.
            let paneUUID = UUID(uuidString: pane.id)
            #if DEBUG
            if paneUUID == nil {
                dlog("pane.metadata.persist.drop workspace=\(id.uuidString.prefix(8)) reason=unparseable_pane_id raw=\(pane.id)")
            }
            #endif
            let (persistedPaneMetadata, persistedPaneSources) = persistedPaneMetadata(forPaneUUID: paneUUID)
            // Remember an open rail per area across relaunch (nil when closed, to keep snapshots minimal).
            let railOpen: Bool? = paneUUID.flatMap { uuid in
                bonsplitController.railOpenPaneIds.contains(PaneID(id: uuid)) ? true : nil
            }
            return .pane(
                SessionAreaLayoutSnapshot(
                    panelIds: panelIds,
                    selectedPanelId: selectedPanelId,
                    id: paneUUID,
                    metadata: persistedPaneMetadata,
                    metadataSources: persistedPaneSources,
                    railOpen: railOpen
                )
            )
        case .split(let split):
            return .split(
                SessionSplitLayoutSnapshot(
                    orientation: split.orientation.lowercased() == "vertical" ? .vertical : .horizontal,
                    dividerPosition: split.dividerPosition,
                    first: sessionLayoutSnapshot(from: split.first),
                    second: sessionLayoutSnapshot(from: split.second)
                )
            )
        }
    }

    /// CMUX-11 Phase 3: pull `PaneMetadataStore` values + sources for a pane,
    /// run them through the persistence bridge, and apply the 64 KiB cap.
    /// Returns `(nil, nil)` when the store is empty or the pane UUID could
    /// not be parsed — keeping snapshots minimal.
    private func persistedPaneMetadata(
        forPaneUUID paneUUID: UUID?
    ) -> ([String: PersistedJSONValue]?, [String: PersistedMetadataSource]?) {
        guard let paneUUID else { return (nil, nil) }
        let snapshot = AreaMetadataStore.shared.getMetadata(workspaceId: id, paneId: paneUUID)
        if snapshot.metadata.isEmpty && snapshot.sources.isEmpty {
            return (nil, nil)
        }
        let bridgedValues = PersistedMetadataBridge.encodeValues(
            snapshot.metadata,
            surfaceIdForLog: paneUUID,
            sources: snapshot.sources
        )
        let cappedValues = PersistedMetadataBridge.enforceSizeCap(
            bridgedValues,
            entityKind: "pane",
            entityId: paneUUID
        )
        let bridgedSources = PersistedMetadataBridge.encodeSources(snapshot.sources)
        let alignedSources = bridgedSources.filter { cappedValues.keys.contains($0.key) }
        return (
            cappedValues.isEmpty ? nil : cappedValues,
            alignedSources.isEmpty ? nil : alignedSources
        )
    }

    private func sessionPanelIDs(for pane: ExternalPaneNode) -> [UUID] {
        var panelIds: [UUID] = []
        var seen = Set<UUID>()
        for bonsplitTab in pane.tabs {
            guard let panelId = sessionPanelID(forExternalTabIDString: bonsplitTab.id) else { continue }
            if seen.insert(panelId).inserted {
                panelIds.append(panelId)
            }
        }
        return panelIds
    }

    private func sessionPanelID(forExternalTabIDString tabIDString: String) -> UUID? {
        guard let tabUUID = UUID(uuidString: tabIDString) else { return nil }
        for (bonsplitTabId, panelId) in bonsplitTabIdToTabId {
            guard let surfaceUUID = sessionSurfaceUUID(for: bonsplitTabId) else { continue }
            if surfaceUUID == tabUUID {
                return panelId
            }
        }
        return nil
    }

    private func sessionSurfaceUUID(for bonsplitTabId: TabID) -> UUID? {
        struct EncodedPanelID: Decodable {
            let id: UUID
        }

        guard let data = try? JSONEncoder().encode(bonsplitTabId),
              let decoded = try? JSONDecoder().decode(EncodedPanelID.self, from: data) else {
            return nil
        }
        return decoded.id
    }

    private func sessionPanelSnapshot(
        panelId: UUID,
        includeScrollback: Bool,
        conversationsByPanelId: [String: PanelConversations]
    ) -> SessionPanelSnapshot? {
        guard let panel = panels[panelId] else { return nil }

        let panelTitle = panelTitle(panelId: panelId)
        let customTitle = panelCustomTitles[panelId]
        let directory = panelDirectories[panelId]
        let isPinned = pinnedPanelIds.contains(panelId)
        let isManuallyUnread = manualUnreadPanelIds.contains(panelId)
        let branchSnapshot = panelGitBranches[panelId].map {
            SessionGitBranchSnapshot(branch: $0.branch, isDirty: $0.isDirty)
        }
        let listeningPorts = (panelListeningPorts[panelId] ?? []).sorted()
        let ttyName = panelTTYNames[panelId]

        let terminalSnapshot: SessionTerminalPanelSnapshot?
        let browserSnapshot: SessionBrowserPanelSnapshot?
        let markdownSnapshot: SessionMarkdownPanelSnapshot?
        switch panel.panelType {
        case .terminal:
            guard let terminalPanel = panel as? TerminalPanel else { return nil }
            terminalSnapshot = SessionTerminalPanelSnapshot.capture(
                workingDirectory: panelDirectories[panelId],
                // An exec fallback has no HCPanelSession after restore, but
                // its saved nonpersistent classification still belongs to
                // this panel. Keep it through the next autosave too.
                hcIdentity: terminalPanel.hcIdentity ?? HCPanelRestoreState.shared.entry(for: panelId)?.identity,
                hcRemoteTarget: terminalPanel.hcRemoteTarget,
                hcSession: HCShardPlacement.shared.home(forPanel: panelId)
                    .flatMap { HCBackendComposition.shared.pool?.shard($0)?.name },
                hcHostEnd: savedHostEnd(terminalPanel),
                hcMigrationEnd: HCPanelRestoreState.shared.entry(for: panelId)?.migrationEnd
            ) {
                let shouldPersistScrollback = terminalPanel.shouldPersistScrollbackForSessionSnapshot()
                let capturedScrollback = includeScrollback && shouldPersistScrollback
                    ? TerminalController.shared.readTerminalTextForSnapshot(
                        terminalPanel: terminalPanel,
                        includeScrollback: true,
                        lineLimit: SessionPersistencePolicy.maxScrollbackLinesPerTerminal
                    )
                    : nil
                return terminalSnapshotScrollback(
                    panelId: panelId, capturedScrollback: capturedScrollback,
                    includeScrollback: includeScrollback,
                    allowFallbackScrollback: shouldPersistScrollback
                )
            }
            browserSnapshot = nil
            markdownSnapshot = nil
        case .browser:
            guard let browserPanel = panel as? BrowserPanel else { return nil }
            terminalSnapshot = nil
            let historySnapshot = browserPanel.sessionNavigationHistorySnapshot()
            browserSnapshot = SessionBrowserPanelSnapshot(
                urlString: browserPanel.preferredURLStringForOmnibar(),
                profileID: browserPanel.profileID,
                shouldRenderWebView: browserPanel.shouldRenderWebView,
                pageZoom: Double(browserPanel.currentPageZoomFactor()),
                developerToolsVisible: browserPanel.isDeveloperToolsVisible(),
                backHistoryURLStrings: historySnapshot.backHistoryURLStrings,
                forwardHistoryURLStrings: historySnapshot.forwardHistoryURLStrings,
                operatorOnly: browserPanel.operatorOnly
            )
            markdownSnapshot = nil
        case .markdown:
            guard let markdownPanel = panel as? MarkdownPanel else { return nil }
            terminalSnapshot = nil
            browserSnapshot = nil
            markdownSnapshot = SessionMarkdownPanelSnapshot(
                filePath: markdownPanel.filePath,
                fontScale: markdownPanel.fontScale,
                theme: markdownPanel.theme,
                typeface: markdownPanel.typeface,
                outlineOpen: markdownPanel.outlineOpen
            )
        }

        var persistedMetadata: [String: PersistedJSONValue]?
        let persistedMetadataSources: [String: PersistedMetadataSource]?
        do {
            let snapshot = PanelMetadataStore.shared.getMetadata(
                workspaceId: id,
                surfaceId: panelId
            )
            if snapshot.metadata.isEmpty && snapshot.sources.isEmpty {
                persistedMetadata = nil
                persistedMetadataSources = nil
            } else {
                let bridgedValues = PersistedMetadataBridge.encodeValues(
                    snapshot.metadata,
                    surfaceIdForLog: panelId,
                    sources: snapshot.sources
                )
                let cappedValues = PersistedMetadataBridge.enforceSizeCap(
                    bridgedValues,
                    surfaceId: panelId
                )
                let bridgedSources = PersistedMetadataBridge.encodeSources(snapshot.sources)
                // If enforceSizeCap dropped keys, drop their sidecars too.
                let alignedSources = bridgedSources.filter { cappedValues.keys.contains($0.key) }
                persistedMetadata = cappedValues.isEmpty ? nil : cappedValues
                persistedMetadataSources = alignedSources.isEmpty ? nil : alignedSources
            }
        }
        // Marks this snapshot as written with launch-stamp tiering (see
        // `Workspace.migrateLaunchStampTiers`); stripped again on restore.
        if persistedMetadata != nil {
            persistedMetadata?[Self.modelTieringMarkerKey] = .string("2")
        }

        // C11-24: lookup the surface's ConversationRefs from the
        // pre-built map (bulk-read once at the workspace level — see
        // `readConversationsByPanelIdSync` in `sessionSnapshot`). The
        // previous implementation did a per-panel sync-bridge here, which
        // deadlocked: this method is `@MainActor`-isolated, the spawned
        // `Task { ... }` inherited that isolation and could not run while
        // main was blocked on `sema.wait`. Every call timed out and the
        // resulting snapshot wrote `.empty` for every panel, regardless of
        // what the live store actually held. Empty `SurfaceConversations`
        // (`active: nil, history: []`) is still written for terminal
        // surfaces with no captured conversation — the empty shape is part
        // of the v1 JSON contract.
        var panelConversations: PanelConversations? = nil
        if !ConversationStorePolicy.isDisabled, panel.panelType == .terminal {
            panelConversations = conversationsByPanelId[panelId.uuidString] ?? .empty
        }
        // C11-164 (RES-2): persist the surface's live activity floor so the
        // Codex/pi/omp scrape disambiguation survives a crash. Only terminal
        // surfaces carry a meaningful floor; `lastActivity(for:)` is a bounded
        // synchronous queue read (no main-thread hot-path work).
        var lastActivityAt: Date? = nil
        if !ConversationStorePolicy.isDisabled, panel.panelType == .terminal {
            lastActivityAt = PanelActivityTracker.shared.lastActivity(for: panelId.uuidString)
        }
        return SessionPanelSnapshot(
            id: panelId,
            createdAt: panel.createdAt,
            type: panel.panelType,
            title: panelTitle,
            customTitle: customTitle,
            customColor: panelCustomColors[panelId],
            directory: directory,
            isPinned: isPinned,
            isManuallyUnread: isManuallyUnread,
            gitBranch: branchSnapshot,
            listeningPorts: listeningPorts,
            ttyName: ttyName,
            terminal: terminalSnapshot,
            browser: browserSnapshot,
            markdown: markdownSnapshot,
            metadata: persistedMetadata,
            metadataSources: persistedMetadataSources,
            surfaceConversations: panelConversations,
            lastActivityAt: lastActivityAt,
            lastSeenAt: PanelSeenTracker.shared.lastSeenAt(panelId: panelId)
        )
    }

    nonisolated static func resolvedSnapshotTerminalScrollback(
        capturedScrollback: String?,
        fallbackScrollback: String?,
        allowFallbackScrollback: Bool = true
    ) -> String? {
        if let captured = SessionPersistencePolicy.truncatedScrollback(capturedScrollback) {
            return captured
        }
        guard allowFallbackScrollback else { return nil }
        return SessionPersistencePolicy.truncatedScrollback(fallbackScrollback)
    }

    private func terminalSnapshotScrollback(
        panelId: UUID,
        capturedScrollback: String?,
        includeScrollback: Bool,
        allowFallbackScrollback: Bool = true
    ) -> String? {
        guard includeScrollback else { return nil }
        let fallback = allowFallbackScrollback ? restoredTerminalScrollbackByPanelId[panelId] : nil
        let resolved = Self.resolvedSnapshotTerminalScrollback(
            capturedScrollback: capturedScrollback,
            fallbackScrollback: fallback,
            allowFallbackScrollback: allowFallbackScrollback
        )
        if let resolved {
            restoredTerminalScrollbackByPanelId[panelId] = resolved
        } else {
            restoredTerminalScrollbackByPanelId.removeValue(forKey: panelId)
        }
        return resolved
    }

    private func restoreSessionLayout(_ layout: SessionWorkspaceLayoutSnapshot) -> [SessionAreaRestoreEntry] {
        guard let rootPaneId = bonsplitController.allPaneIds.first else {
            return []
        }

        var leaves: [SessionAreaRestoreEntry] = []
        restoreSessionLayoutNode(layout, inPane: rootPaneId, leaves: &leaves)
        return leaves
    }

    private func restoreSessionLayoutNode(
        _ node: SessionWorkspaceLayoutSnapshot,
        inPane paneId: PaneID,
        leaves: inout [SessionAreaRestoreEntry]
    ) {
        switch node {
        case .pane(let pane):
            leaves.append(SessionAreaRestoreEntry(paneId: paneId, snapshot: pane))
        case .split(let split):
            // Build layout with Bonsplit placeholders only. A terminal anchor
            // would authorize a fresh hc create unrelated to any saved panel.
            let previousProgrammaticSplit = isProgrammaticSplit
            isProgrammaticSplit = true
            let secondPaneId = bonsplitController.splitPane(
                paneId, orientation: split.orientation.splitOrientation
            )
            isProgrammaticSplit = previousProgrammaticSplit
            guard let secondPaneId else {
                leaves.append(
                    SessionAreaRestoreEntry(
                        paneId: paneId,
                        snapshot: SessionAreaLayoutSnapshot(panelIds: [], selectedPanelId: nil)
                    )
                )
                return
            }

            restoreSessionLayoutNode(split.first, inPane: paneId, leaves: &leaves)
            restoreSessionLayoutNode(split.second, inPane: secondPaneId, leaves: &leaves)
        }
    }

    private func restorePane(
        _ paneId: PaneID,
        snapshot: SessionAreaLayoutSnapshot,
        panelSnapshotsById: [UUID: SessionPanelSnapshot]
    ) {
        let existingTabs = bonsplitController.tabs(inPane: paneId)
        let existingPanelIds = existingTabs
            .compactMap { tabIdFromBonsplitTabId($0.id) }
        let placeholderTabs = existingTabs.filter { tabIdFromBonsplitTabId($0.id) == nil }
        let desiredPanelIds = snapshot.panelIds.filter { panelSnapshotsById[$0] != nil }

        var createdPanelIds: [UUID] = []
        for desiredPanelId in desiredPanelIds {
            guard let panelSnapshot = panelSnapshotsById[desiredPanelId] else { continue }
            guard let createdPanelId = createPanel(from: panelSnapshot, inPane: paneId) else { continue }
            createdPanelIds.append(createdPanelId)
        }

        if snapshot.railOpen == true {
            bonsplitController.restoreRailOpen(true, inPane: paneId)
        }

        guard !createdPanelIds.isEmpty else { return }

        for existingPanelId in existingPanelIds where !createdPanelIds.contains(existingPanelId) {
            _ = closePanel(existingPanelId, force: true)
        }
        for placeholder in placeholderTabs { bonsplitController.closeTab(placeholder.id) }

        for (index, panelId) in createdPanelIds.enumerated() {
            _ = reorderSurface(panelId: panelId, toIndex: index)
        }

        let selectedPanelId: UUID? = snapshot.selectedPanelId ?? createdPanelIds.first

        if let selectedPanelId,
           let selectedBonsplitTabId = bonsplitTabIdFromTabId(selectedPanelId) {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(selectedBonsplitTabId)
        }
    }

    private func createPanel(from snapshot: SessionPanelSnapshot, inPane paneId: PaneID) -> UUID? {
        // Tier 1 persistence: restore-time ID injection. Pass the snapshot's
        // id through to the panel constructor so external consumers
        // (surface.list callers, cached-id scripts) see the same UUID across
        // restarts.
        let restoredPanelId: UUID? = snapshot.id

        switch snapshot.type {
        case .terminal:
            let workingDirectory = snapshot.terminal?.workingDirectory ?? snapshot.directory ?? currentDirectory
            // A corrupted identity must never attach another panel's terminal.
            if let identity = snapshot.terminal?.hcIdentity, identity.panelID != snapshot.id { return nil }
            let persistent = HCPanelRestoreState.shared.entry(for: snapshot.id)?.identity.persistence == .persistent
            let replayableScrollback = persistent ? nil : snapshot.terminal?.replayableScrollback
            let replayEnvironment = SessionScrollbackReplayStore.replayEnvironment(
                for: replayableScrollback
            )
            guard let terminalPanel = newTerminalSurface(
                inPane: paneId,
                focus: false,
                workingDirectory: workingDirectory,
                startupEnvironment: replayEnvironment,
                panelId: restoredPanelId,
                createdAt: snapshot.createdAt,
                machine: snapshot.terminal?.hcRemoteTarget.map { .restored($0) } ?? .local
            ) else {
                return nil
            }
            let fallbackScrollback = SessionPersistencePolicy.truncatedScrollback(replayableScrollback)
            if let fallbackScrollback {
                restoredTerminalScrollbackByPanelId[terminalPanel.id] = fallbackScrollback
            } else {
                restoredTerminalScrollbackByPanelId.removeValue(forKey: terminalPanel.id)
            }
            applySessionPanelMetadata(snapshot, toPanelId: terminalPanel.id)
            return terminalPanel.id
        case .browser:
            let initialURL = snapshot.browser?.urlString.flatMap { URL(string: $0) }
            // C11-25 fix S4+E1: when the persisted snapshot says the panel
            // was hibernated, construct it natively in `.hibernated` so the
            // initial WKWebView load never fires for `initialURL` —
            // matches the executor-driven restore path and closes the same
            // privacy/billing leak on session-snapshot restore.
            let restoredHibernated = snapshotRequestsHibernated(snapshot)
            // C11H-228: a `c11 show` viewer comes back as a viewer, with its
            // own store and scheme handler, loading what it showed.
            let showSession = ShowViewerSession.restored(from: snapshot.metadata
                .flatMap { $0[ShowSpec.metadataKey] }
                .map { PersistedMetadataBridge.decodeValues([ShowSpec.metadataKey: $0])[ShowSpec.metadataKey] as Any })
            // Its saved page (hash included) and hibernation come back as the
            // operator left them; a linked machine's URL is checked again first.
            let showLoad = showSession.map {
                ShowViewerController.restoredLoad(session: $0, savedURL: initialURL, hibernated: restoredHibernated)
            }
            let restoredURL: URL? = {
                guard let showLoad else { return initialURL }
                switch showLoad {
                case .savedURL, .hibernated: return initialURL
                case .preflight, .source: return nil
                }
            }()
            guard let browserPanel = newBrowserSurface(
                inPane: paneId,
                url: restoredURL,
                focus: false,
                preferredProfileID: snapshot.browser?.profileID,
                panelId: restoredPanelId,
                pendingHibernate: restoredHibernated,
                createdAt: snapshot.createdAt,
                showViewer: showSession,
                operatorOnly: snapshot.browser?.operatorOnly
            ) else {
                return nil
            }
            applySessionPanelMetadata(snapshot, toPanelId: browserPanel.id)
            if let showSession, let showLoad {
                ShowViewerController.shared.adoptRestored(showSession, panel: browserPanel, workspace: self,
                                                          openedAt: snapshot.createdAt, load: showLoad)
            }
            return browserPanel.id
        case .markdown:
            // C11H-228: a markdown viewer of another machine's file comes back
            // fed by its fetcher, never as a local path.
            let showSession = ShowViewerSession.restored(from: snapshot.metadata
                .flatMap { $0[ShowSpec.metadataKey] }
                .map { PersistedMetadataBridge.decodeValues([ShowSpec.metadataKey: $0])[ShowSpec.metadataKey] as Any })
            let remoteKey = showSession.flatMap { $0.origin.isRemote ? $0.address.absoluteString : nil }
            guard let markdownPanel = newMarkdownPanel(
                inPane: paneId,
                filePath: remoteKey == nil ? snapshot.markdown?.filePath : nil,
                focus: false,
                panelId: restoredPanelId,
                createdAt: snapshot.createdAt,
                remoteShowKey: remoteKey
            ) else {
                return nil
            }
            markdownPanel.applyRestoredPresentation(snapshot.markdown ?? SessionMarkdownPanelSnapshot())
            applySessionPanelMetadata(snapshot, toPanelId: markdownPanel.id)
            if let showSession {
                ShowViewerController.shared.adoptRestored(showSession, panel: markdownPanel, workspace: self,
                                                          openedAt: snapshot.createdAt, load: .source)
            }
            return markdownPanel.id
        }
    }

    /// C11-25 fix S4+E1: returns `true` when the persisted session
    /// snapshot's per-surface metadata pinned the panel to
    /// `lifecycle_state == "hibernated"`. Used by `createPanel` to
    /// suppress the initial WKWebView navigate so a restored hibernated
    /// browser never briefly hits the network for its persisted URL.
    private func snapshotRequestsHibernated(_ snapshot: SessionPanelSnapshot) -> Bool {
        guard let metadata = snapshot.metadata,
              case .string(let raw)? = metadata[MetadataKey.lifecycleState] else {
            return false
        }
        return raw == PanelLifecycleState.hibernated.rawValue
    }

    private func applySessionPanelMetadata(_ snapshot: SessionPanelSnapshot, toPanelId panelId: UUID) {
        // C11-243: restore the persisted last-seen stamp onto the created panel id.
        if let lastSeenAt = snapshot.lastSeenAt {
            PanelSeenTracker.shared.seed(panelId: panelId, at: lastSeenAt)
        }
        if let title = snapshot.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            panelTitles[panelId] = title
        }

        setPanelCustomTitle(panelId: panelId, title: snapshot.customTitle)
        setPanelCustomColor(panelId: panelId, color: snapshot.customColor)
        setPanelPinned(panelId: panelId, pinned: snapshot.isPinned)

        if snapshot.isManuallyUnread {
            markPanelUnread(panelId)
        } else {
            clearManualUnread(panelId: panelId)
        }

        if let directory = snapshot.directory?.trimmingCharacters(in: .whitespacesAndNewlines), !directory.isEmpty {
            updatePanelDirectory(panelId: panelId, directory: directory)
        }

        if let branch = snapshot.gitBranch {
            panelGitBranches[panelId] = SidebarGitBranchState(branch: branch.branch, isDirty: branch.isDirty)
        } else {
            panelGitBranches.removeValue(forKey: panelId)
        }

        panelListeningPorts[panelId] = Array(Set(snapshot.listeningPorts)).sorted()

        if let ttyName = snapshot.ttyName?.trimmingCharacters(in: .whitespacesAndNewlines), !ttyName.isEmpty {
            panelTTYNames[panelId] = ttyName
        } else {
            panelTTYNames.removeValue(forKey: panelId)
        }

        if let browserSnapshot = snapshot.browser,
           let browserPanel = browserPanel(for: panelId) {
            browserPanel.restoreSessionNavigationHistory(
                backHistoryURLStrings: browserSnapshot.backHistoryURLStrings ?? [],
                forwardHistoryURLStrings: browserSnapshot.forwardHistoryURLStrings ?? [],
                currentURLString: browserSnapshot.urlString
            )

            let pageZoom = CGFloat(max(0.25, min(5.0, browserSnapshot.pageZoom)))
            if pageZoom.isFinite {
                _ = browserPanel.setPageZoomFactor(pageZoom)
            }

            if browserSnapshot.developerToolsVisible {
                _ = browserPanel.showDeveloperTools()
                browserPanel.requestDeveloperToolsRefreshAfterNextAttach(reason: "session_restore")
            } else {
                _ = browserPanel.hideDeveloperTools()
            }
        }
    }

    private func applySessionDividerPositions(
        snapshotNode: SessionWorkspaceLayoutSnapshot,
        liveNode: ExternalTreeNode
    ) {
        switch (snapshotNode, liveNode) {
        case (.split(let snapshotSplit), .split(let liveSplit)):
            if let splitID = UUID(uuidString: liveSplit.id) {
                _ = bonsplitController.setDividerPosition(
                    CGFloat(snapshotSplit.dividerPosition),
                    forSplit: splitID,
                    fromExternal: true
                )
            }
            applySessionDividerPositions(snapshotNode: snapshotSplit.first, liveNode: liveSplit.first)
            applySessionDividerPositions(snapshotNode: snapshotSplit.second, liveNode: liveSplit.second)
        default:
            return
        }
    }
}

final class WorkspaceRemoteDaemonPendingCallRegistry {
    final class PendingCall {
        let id: Int
        fileprivate let semaphore = DispatchSemaphore(value: 0)
        fileprivate var response: [String: Any]?
        fileprivate var failureMessage: String?

        fileprivate init(id: Int) {
            self.id = id
        }
    }

    enum WaitOutcome {
        case response([String: Any])
        case failure(String)
        case missing
        case timedOut
    }

    private let queue = DispatchQueue(label: "com.stage11.c11.remote-ssh.daemon-rpc.pending.\(UUID().uuidString)")
    private var nextRequestID = 1
    private var pendingCalls: [Int: PendingCall] = [:]

    func reset() {
        queue.sync {
            nextRequestID = 1
            pendingCalls.removeAll(keepingCapacity: false)
        }
    }

    func register() -> PendingCall {
        queue.sync {
            let call = PendingCall(id: nextRequestID)
            nextRequestID += 1
            pendingCalls[call.id] = call
            return call
        }
    }

    @discardableResult
    func resolve(id: Int, payload: [String: Any]) -> Bool {
        queue.sync {
            guard let pendingCall = pendingCalls[id] else { return false }
            pendingCall.response = payload
            pendingCall.semaphore.signal()
            return true
        }
    }

    func failAll(_ message: String) {
        queue.sync {
            let calls = Array(pendingCalls.values)
            for call in calls {
                guard call.response == nil, call.failureMessage == nil else { continue }
                call.failureMessage = message
                call.semaphore.signal()
            }
        }
    }

    func remove(_ call: PendingCall) {
        _ = queue.sync {
            pendingCalls.removeValue(forKey: call.id)
        }
    }

    func wait(for call: PendingCall, timeout: TimeInterval) -> WaitOutcome {
        if call.semaphore.wait(timeout: .now() + timeout) == .timedOut {
            _ = queue.sync {
                pendingCalls.removeValue(forKey: call.id)
            }
            // A response can win the race immediately before timeout cleanup removes the call.
            // Drain any late signal so DispatchSemaphore is not deallocated with a positive count.
            _ = call.semaphore.wait(timeout: .now())
            return .timedOut
        }

        return queue.sync {
            guard let pendingCall = pendingCalls.removeValue(forKey: call.id) else {
                return .missing
            }
            if let failure = pendingCall.failureMessage {
                return .failure(failure)
            }
            guard let response = pendingCall.response else {
                return .missing
            }
            return .response(response)
        }
    }
}

/// What c11's own ssh and scp inherit: the app's environment (the ssh agent's
/// variables included) without the socket password, which an ssh config that
/// sends `C11_*` (SendEnv) would hand to the other machine (C11-752).
enum WorkspaceRemoteSSHEnvironment {
    static func current() -> [String: String] {
        ProcessInfo.processInfo.environment.filter { !["C11_SOCKET_PASSWORD", "CMUX_SOCKET_PASSWORD"].contains($0.key) }
    }
}

final class WorkspaceRemoteDaemonRPCClient: RemoteProxyStreamTransport {
    private static let maxStdoutBufferBytes = 256 * 1024
    static let requiredProxyStreamCapability = "proxy.stream.push"

    typealias StreamEvent = RemoteProxyStreamEvent

    private struct StreamSubscription {
        let queue: DispatchQueue
        let handler: (StreamEvent) -> Void
    }

    private let configuration: WorkspaceRemoteConfiguration
    private let remotePath: String
    private let onUnexpectedTermination: (String) -> Void
    private let writeQueue = DispatchQueue(label: "com.stage11.c11.remote-ssh.daemon-rpc.write.\(UUID().uuidString)")
    private let stateQueue = DispatchQueue(label: "com.stage11.c11.remote-ssh.daemon-rpc.state.\(UUID().uuidString)")
    private let pendingCalls = WorkspaceRemoteDaemonPendingCallRegistry()

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var stderrHandle: FileHandle?
    private var isClosed = true
    private var shouldReportTermination = true

    private var stdoutBuffer = Data()
    private var stderrBuffer = ""
    private var streamSubscriptions: [String: StreamSubscription] = [:]

    init(
        configuration: WorkspaceRemoteConfiguration,
        remotePath: String,
        onUnexpectedTermination: @escaping (String) -> Void
    ) {
        self.configuration = configuration
        self.remotePath = remotePath
        self.onUnexpectedTermination = onUnexpectedTermination
    }

    func start() throws {
        let process = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()

        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = Self.daemonArguments(configuration: configuration, remotePath: remotePath)
        process.environment = WorkspaceRemoteSSHEnvironment.current()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            self?.stateQueue.async {
                self?.consumeStdoutData(data)
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            self?.stateQueue.async {
                self?.consumeStderrData(data)
            }
        }
        process.terminationHandler = { [weak self] terminated in
            self?.stateQueue.async {
                self?.handleProcessTermination(terminated)
            }
        }

        do {
            try process.run()
        } catch {
            throw NSError(domain: "cmux.remote.daemon.rpc", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to launch SSH daemon transport: \(error.localizedDescription)",
            ])
        }

        stateQueue.sync {
            self.process = process
            self.stdinHandle = stdinPipe.fileHandleForWriting
            self.stdoutHandle = stdoutPipe.fileHandleForReading
            self.stderrHandle = stderrPipe.fileHandleForReading
            self.isClosed = false
            self.shouldReportTermination = true
            self.stdoutBuffer = Data()
            self.stderrBuffer = ""
            self.streamSubscriptions.removeAll(keepingCapacity: false)
        }
        pendingCalls.reset()

        do {
            let hello = try call(method: "hello", params: [:], timeout: 8.0)
            let capabilities = (hello["capabilities"] as? [String]) ?? []
            guard capabilities.contains(Self.requiredProxyStreamCapability) else {
                throw NSError(domain: "cmux.remote.daemon.rpc", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "remote daemon missing required capability \(Self.requiredProxyStreamCapability)",
                ])
            }
        } catch {
            stop(suppressTerminationCallback: true)
            throw error
        }
    }

    func stop() {
        stop(suppressTerminationCallback: true)
    }

    func openStream(host: String, port: Int, timeoutMs: Int) throws -> String {
        let result = try call(
            method: "proxy.open",
            params: [
                "host": host,
                "port": port,
                "timeout_ms": timeoutMs,
            ],
            timeout: 12.0
        )
        let streamID = (result["stream_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !streamID.isEmpty else {
            throw NSError(domain: "cmux.remote.daemon.rpc", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "proxy.open missing stream_id",
            ])
        }
        return streamID
    }

    func writeStream(streamID: String, data: Data) throws {
        _ = try call(
            method: "proxy.write",
            params: [
                "stream_id": streamID,
                "data_base64": data.base64EncodedString(),
            ],
            timeout: 8.0
        )
    }

    func attachStream(
        streamID: String,
        queue: DispatchQueue,
        onEvent: @escaping (StreamEvent) -> Void
    ) throws {
        let trimmedStreamID = streamID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedStreamID.isEmpty else {
            throw NSError(domain: "cmux.remote.daemon.rpc", code: 17, userInfo: [
                NSLocalizedDescriptionKey: "proxy.stream.subscribe requires stream_id",
            ])
        }

        stateQueue.sync {
            streamSubscriptions[trimmedStreamID] = StreamSubscription(queue: queue, handler: onEvent)
        }

        do {
            _ = try call(
                method: "proxy.stream.subscribe",
                params: ["stream_id": trimmedStreamID],
                timeout: 8.0
            )
        } catch {
            unregisterStream(streamID: trimmedStreamID)
            throw error
        }
    }

    func unregisterStream(streamID: String) {
        let trimmedStreamID = streamID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedStreamID.isEmpty else { return }
        _ = stateQueue.sync {
            streamSubscriptions.removeValue(forKey: trimmedStreamID)
        }
    }

    func closeStream(streamID: String) {
        unregisterStream(streamID: streamID)
        _ = try? call(
            method: "proxy.close",
            params: ["stream_id": streamID],
            timeout: 4.0
        )
    }

    private func call(method: String, params: [String: Any], timeout: TimeInterval) throws -> [String: Any] {
        let pendingCall = pendingCalls.register()
        let requestID = pendingCall.id

        let payload: Data
        do {
            payload = try Self.encodeJSON([
                "id": requestID,
                "method": method,
                "params": params,
            ])
        } catch {
            pendingCalls.remove(pendingCall)
            throw NSError(domain: "cmux.remote.daemon.rpc", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "failed to encode daemon RPC request \(method): \(error.localizedDescription)",
            ])
        }

        do {
            try writeQueue.sync {
                try writePayload(payload)
            }
        } catch {
            pendingCalls.remove(pendingCall)
            throw error
        }

        let response: [String: Any]
        switch pendingCalls.wait(for: pendingCall, timeout: timeout) {
        case .timedOut:
            stop(suppressTerminationCallback: false)
            throw NSError(domain: "cmux.remote.daemon.rpc", code: 11, userInfo: [
                NSLocalizedDescriptionKey: "daemon RPC timeout waiting for \(method) response",
            ])
        case .failure(let failure):
            throw NSError(domain: "cmux.remote.daemon.rpc", code: 12, userInfo: [
                NSLocalizedDescriptionKey: failure,
            ])
        case .missing:
            throw NSError(domain: "cmux.remote.daemon.rpc", code: 13, userInfo: [
                NSLocalizedDescriptionKey: "daemon RPC \(method) returned empty response",
            ])
        case .response(let pendingResponse):
            response = pendingResponse
        }

        let ok = (response["ok"] as? Bool) ?? false
        if ok {
            return (response["result"] as? [String: Any]) ?? [:]
        }

        let errorObject = (response["error"] as? [String: Any]) ?? [:]
        let code = (errorObject["code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "rpc_error"
        let message = (errorObject["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "daemon RPC call failed"
        throw NSError(domain: "cmux.remote.daemon.rpc", code: 14, userInfo: [
            NSLocalizedDescriptionKey: "\(method) failed (\(code)): \(message)",
        ])
    }

    private func writePayload(_ payload: Data) throws {
        let stdinHandle: FileHandle = stateQueue.sync {
            self.stdinHandle ?? FileHandle.nullDevice
        }
        if stdinHandle === FileHandle.nullDevice {
            throw NSError(domain: "cmux.remote.daemon.rpc", code: 15, userInfo: [
                NSLocalizedDescriptionKey: "daemon transport is not connected",
            ])
        }
        do {
            try stdinHandle.write(contentsOf: payload)
            try stdinHandle.write(contentsOf: Data([0x0A]))
        } catch {
            stop(suppressTerminationCallback: false)
            throw NSError(domain: "cmux.remote.daemon.rpc", code: 16, userInfo: [
                NSLocalizedDescriptionKey: "failed writing daemon RPC request: \(error.localizedDescription)",
            ])
        }
    }

    private func consumeStdoutData(_ data: Data) {
        guard !data.isEmpty else {
            signalPendingFailureLocked("daemon transport closed stdout")
            return
        }

        stdoutBuffer.append(data)
        if stdoutBuffer.count > Self.maxStdoutBufferBytes {
            stdoutBuffer.removeAll(keepingCapacity: false)
            signalPendingFailureLocked("daemon transport stdout exceeded \(Self.maxStdoutBufferBytes) bytes without message framing")
            process?.terminate()
            return
        }
        while let newlineIndex = stdoutBuffer.firstIndex(of: 0x0A) {
            var lineData = Data(stdoutBuffer[..<newlineIndex])
            stdoutBuffer.removeSubrange(...newlineIndex)

            if let carriageIndex = lineData.lastIndex(of: 0x0D), carriageIndex == lineData.index(before: lineData.endIndex) {
                lineData.remove(at: carriageIndex)
            }
            guard !lineData.isEmpty else { continue }

            guard let payload = try? JSONSerialization.jsonObject(with: lineData, options: []) as? [String: Any] else {
                continue
            }

            if let responseID = Self.responseID(in: payload) {
                _ = pendingCalls.resolve(id: responseID, payload: payload)
                continue
            }

            consumeEventPayload(payload)
        }
    }

    private func consumeStderrData(_ data: Data) {
        guard !data.isEmpty else { return }
        guard let chunk = String(data: data, encoding: .utf8), !chunk.isEmpty else { return }
        stderrBuffer.append(chunk)
        if stderrBuffer.count > 8192 {
            stderrBuffer.removeFirst(stderrBuffer.count - 8192)
        }
    }

    private func consumeEventPayload(_ payload: [String: Any]) {
        guard let eventName = (payload["event"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !eventName.isEmpty,
              let streamID = (payload["stream_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !streamID.isEmpty else {
            return
        }

        let subscription: StreamSubscription?
        let event: StreamEvent?
        switch eventName {
        case "proxy.stream.data":
            subscription = streamSubscriptions[streamID]
            event = .data(Self.decodeBase64Data(payload["data_base64"]))

        case "proxy.stream.eof":
            subscription = streamSubscriptions.removeValue(forKey: streamID)
            event = .eof(Self.decodeBase64Data(payload["data_base64"]))

        case "proxy.stream.error":
            subscription = streamSubscriptions.removeValue(forKey: streamID)
            let detail = ((payload["error"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? "stream error"
            event = .error(detail)

        default:
            return
        }

        guard let subscription, let event else { return }
        subscription.queue.async {
            subscription.handler(event)
        }
    }

    private func handleProcessTermination(_ process: Process) {
        let shouldNotify: Bool = {
            guard self.process === process else { return false }
            return !isClosed && shouldReportTermination
        }()
        let detail = Self.bestErrorLine(stderr: stderrBuffer) ?? "daemon transport exited with status \(process.terminationStatus)"

        isClosed = true
        self.process = nil
        stdinHandle = nil
        stdoutHandle?.readabilityHandler = nil
        stdoutHandle = nil
        stderrHandle?.readabilityHandler = nil
        stderrHandle = nil
        streamSubscriptions.removeAll(keepingCapacity: false)
        signalPendingFailureLocked(detail)

        guard shouldNotify else { return }
        onUnexpectedTermination(detail)
    }

    private func stop(suppressTerminationCallback: Bool) {
        let captured: (Process?, FileHandle?, FileHandle?, FileHandle?, Bool, String) = stateQueue.sync {
            let detail = Self.bestErrorLine(stderr: stderrBuffer) ?? "daemon transport stopped"
            let shouldNotify = !suppressTerminationCallback && !isClosed
            shouldReportTermination = !suppressTerminationCallback
            if isClosed {
                return (nil, nil, nil, nil, false, detail)
            }

            isClosed = true
            signalPendingFailureLocked("daemon transport stopped")
            let capturedProcess = process
            let capturedStdin = stdinHandle
            let capturedStdout = stdoutHandle
            let capturedStderr = stderrHandle

            process = nil
            stdinHandle = nil
            stdoutHandle = nil
            stderrHandle = nil
            streamSubscriptions.removeAll(keepingCapacity: false)
            return (capturedProcess, capturedStdin, capturedStdout, capturedStderr, shouldNotify, detail)
        }

        captured.2?.readabilityHandler = nil
        captured.3?.readabilityHandler = nil
        try? captured.1?.close()
        try? captured.2?.close()
        try? captured.3?.close()
        if let process = captured.0, process.isRunning {
            process.terminate()
        }
        if captured.4 {
            onUnexpectedTermination(captured.5)
        }
    }

    private func signalPendingFailureLocked(_ message: String) {
        pendingCalls.failAll(message)
    }

    private static func responseID(in payload: [String: Any]) -> Int? {
        if let intValue = payload["id"] as? Int {
            return intValue
        }
        if let numberValue = payload["id"] as? NSNumber {
            return numberValue.intValue
        }
        return nil
    }

    private static func decodeBase64Data(_ value: Any?) -> Data {
        guard let encoded = value as? String, !encoded.isEmpty else { return Data() }
        return Data(base64Encoded: encoded) ?? Data()
    }

    private static func encodeJSON(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [])
    }

    private static func daemonArguments(configuration: WorkspaceRemoteConfiguration, remotePath: String) -> [String] {
        let script = "exec \(shellSingleQuoted(remotePath)) serve --stdio"
        // Use non-login sh so remote ~/.profile noise does not interfere with daemon transport startup.
        let command = "sh -c \(shellSingleQuoted(script))"
        return ["-T", "-S", "none"]
            + sshCommonArguments(configuration: configuration, batchMode: true)
            + ["-o", "RequestTTY=no", configuration.destination, command]
    }

    private static let batchSSHControlOptionKeys: Set<String> = [
        "controlmaster",
        "controlpersist",
    ]

    private static func sshCommonArguments(configuration: WorkspaceRemoteConfiguration, batchMode: Bool) -> [String] {
        let effectiveSSHOptions: [String] = {
            if batchMode {
                return backgroundSSHOptions(configuration.sshOptions)
            }
            return normalizedSSHOptions(configuration.sshOptions)
        }()
        var args: [String] = [
            "-o", "ConnectTimeout=6",
            "-o", "ServerAliveInterval=20",
            "-o", "ServerAliveCountMax=2",
        ]
        if !hasSSHOptionKey(effectiveSSHOptions, key: "StrictHostKeyChecking") {
            args += ["-o", "StrictHostKeyChecking=accept-new"]
        }
        if batchMode {
            args += ["-o", "BatchMode=yes"]
            // Batch helpers should reuse an existing ControlPath if one was configured,
            // but must never try to negotiate a new master connection.
            args += ["-o", "ControlMaster=no"]
        }
        if let port = configuration.port {
            args += ["-p", String(port)]
        }
        if let identityFile = configuration.identityFile,
           !identityFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args += ["-i", identityFile]
        }
        for option in effectiveSSHOptions {
            args += ["-o", option]
        }
        return args
    }

    private static func hasSSHOptionKey(_ options: [String], key: String) -> Bool {
        let loweredKey = key.lowercased()
        for option in options {
            let token = sshOptionKey(option)
            if token == loweredKey {
                return true
            }
        }
        return false
    }

    private static func normalizedSSHOptions(_ options: [String]) -> [String] {
        options.compactMap { option in
            let trimmed = option.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return trimmed
        }
    }

    private static func backgroundSSHOptions(_ options: [String]) -> [String] {
        normalizedSSHOptions(options).filter { option in
            guard let key = sshOptionKey(option) else { return false }
            return !batchSSHControlOptionKeys.contains(key)
        }
    }

    private static func sshOptionKey(_ option: String) -> String? {
        let trimmed = option.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed
            .split(whereSeparator: { $0 == "=" || $0.isWhitespace })
            .first
            .map(String.init)?
            .lowercased()
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func bestErrorLine(stderr: String) -> String? {
        let lines = stderr
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for line in lines.reversed() where !isNoiseLine(line) {
            return line
        }
        return lines.last
    }

    private static func isNoiseLine(_ line: String) -> Bool {
        let lowered = line.lowercased()
        if lowered.hasPrefix("warning: permanently added") { return true }
        if lowered.hasPrefix("debug") { return true }
        if lowered.hasPrefix("transferred:") { return true }
        if lowered.hasPrefix("openbsd_") { return true }
        if lowered.contains("pseudo-terminal will not be allocated") { return true }
        return false
    }
}

enum RemoteLoopbackHTTPRequestRewriter {
    private static let headerDelimiter = Data([0x0d, 0x0a, 0x0d, 0x0a])
    private static let canonicalLoopbackHost = "localhost"
    private static let requestLineMethods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "TRACE", "PRI"]

    static func rewriteIfNeeded(data: Data, aliasHost: String) -> Data {
        rewriteIfNeeded(data: data, aliasHost: aliasHost, allowIncompleteHeadersAtEOF: false)
    }

    static func rewriteIfNeeded(data: Data, aliasHost: String, allowIncompleteHeadersAtEOF: Bool) -> Data {
        let headerData: Data
        let remainder: Data

        if let headerRange = data.range(of: headerDelimiter) {
            headerData = Data(data[..<headerRange.upperBound])
            remainder = Data(data[headerRange.upperBound...])
        } else if allowIncompleteHeadersAtEOF {
            headerData = data
            remainder = Data()
        } else {
            return data
        }

        guard let headerText = String(data: headerData, encoding: .utf8) else { return data }

        var lines = headerText.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return data }
        guard let requestLineIndex = lines.firstIndex(where: { !$0.isEmpty }) else { return data }
        guard requestLineLooksHTTP(lines[requestLineIndex]) else { return data }

        let rewrittenRequestLine = rewriteRequestLine(lines[requestLineIndex], aliasHost: aliasHost)
        if rewrittenRequestLine != lines[requestLineIndex] {
            lines[requestLineIndex] = rewrittenRequestLine
        }

        for index in (requestLineIndex + 1)..<lines.count where !lines[index].isEmpty {
            lines[index] = rewriteHeaderLine(lines[index], aliasHost: aliasHost)
        }

        let rewrittenHeaderText = lines.joined(separator: "\r\n")
        guard rewrittenHeaderText != headerText else { return data }
        return Data(rewrittenHeaderText.utf8) + remainder
    }

    private static func requestLineLooksHTTP(_ requestLine: String) -> Bool {
        let trimmed = requestLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let method = trimmed.split(separator: " ", maxSplits: 1).first.map(String.init)?.uppercased() ?? ""
        return requestLineMethods.contains(method)
    }

    private static func rewriteRequestLine(_ requestLine: String, aliasHost: String) -> String {
        let trimmed = requestLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count >= 3 else { return requestLine }

        var components = URLComponents(string: String(parts[1]))
        guard let host = components?.host,
              BrowserInsecureHTTPSettings.normalizeHost(host) == BrowserInsecureHTTPSettings.normalizeHost(aliasHost) else {
            return requestLine
        }
        components?.host = canonicalLoopbackHost
        guard let rewrittenURL = components?.string else { return requestLine }

        var rewritten = parts
        rewritten[1] = Substring(rewrittenURL)
        let leadingTrivia = requestLine.prefix { $0.isWhitespace || $0.isNewline }
        let trailingTrivia = String(requestLine.reversed().prefix { $0.isWhitespace || $0.isNewline }.reversed())
        return String(leadingTrivia) + rewritten.joined(separator: " ") + trailingTrivia
    }

    private static func rewriteHeaderLine(_ line: String, aliasHost: String) -> String {
        guard let colonIndex = line.firstIndex(of: ":") else { return line }
        let name = line[..<colonIndex].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let valueStart = line.index(after: colonIndex)
        let rawValue = line[valueStart...].trimmingCharacters(in: .whitespacesAndNewlines)

        switch name {
        case "host":
            guard let rewrittenHost = rewriteHostValue(rawValue, aliasHost: aliasHost) else { return line }
            return "\(line[..<valueStart]) \(rewrittenHost)"
        case "origin", "referer":
            guard let rewrittenURL = rewriteURLValue(rawValue, aliasHost: aliasHost) else { return line }
            return "\(line[..<valueStart]) \(rewrittenURL)"
        default:
            return line
        }
    }

    private static func rewriteHostValue(_ value: String, aliasHost: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("["),
           let closing = trimmed.firstIndex(of: "]") {
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closing])
            guard BrowserInsecureHTTPSettings.normalizeHost(host) == BrowserInsecureHTTPSettings.normalizeHost(aliasHost) else {
                return nil
            }
            let remainder = String(trimmed[closing...].dropFirst())
            return canonicalLoopbackHost + remainder
        }

        if let colonIndex = trimmed.lastIndex(of: ":"), !trimmed[..<colonIndex].contains(":") {
            let host = String(trimmed[..<colonIndex])
            guard BrowserInsecureHTTPSettings.normalizeHost(host) == BrowserInsecureHTTPSettings.normalizeHost(aliasHost) else {
                return nil
            }
            return canonicalLoopbackHost + trimmed[colonIndex...]
        }

        guard BrowserInsecureHTTPSettings.normalizeHost(trimmed) == BrowserInsecureHTTPSettings.normalizeHost(aliasHost) else {
            return nil
        }
        return canonicalLoopbackHost
    }

    private static func rewriteURLValue(_ value: String, aliasHost: String) -> String? {
        var components = URLComponents(string: value)
        guard let host = components?.host,
              BrowserInsecureHTTPSettings.normalizeHost(host) == BrowserInsecureHTTPSettings.normalizeHost(aliasHost) else {
            return nil
        }
        components?.host = canonicalLoopbackHost
        return components?.string
    }
}

struct RemoteLoopbackHTTPRequestStreamRewriter {
    private static let maxHeaderBytes = 64 * 1024
    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])

    private let aliasHost: String
    private var pendingHeaderBytes = Data()
    private var hasForwardedHeaders = false

    init(aliasHost: String) {
        self.aliasHost = aliasHost
    }

    mutating func rewriteNextChunk(_ data: Data, eof: Bool) -> Data {
        guard !hasForwardedHeaders else { return data }

        pendingHeaderBytes.append(data)
        if pendingHeaderBytes.count > Self.maxHeaderBytes {
            hasForwardedHeaders = true
            let payload = pendingHeaderBytes
            pendingHeaderBytes = Data()
            return RemoteLoopbackHTTPRequestRewriter.rewriteIfNeeded(
                data: payload,
                aliasHost: aliasHost,
                allowIncompleteHeadersAtEOF: true
            )
        }

        guard pendingHeaderBytes.range(of: Self.headerDelimiter) != nil else {
            guard eof else { return Data() }
            hasForwardedHeaders = true
            let payload = pendingHeaderBytes
            pendingHeaderBytes = Data()
            return RemoteLoopbackHTTPRequestRewriter.rewriteIfNeeded(
                data: payload,
                aliasHost: aliasHost,
                allowIncompleteHeadersAtEOF: true
            )
        }

        hasForwardedHeaders = true
        let payload = pendingHeaderBytes
        pendingHeaderBytes = Data()
        return RemoteLoopbackHTTPRequestRewriter.rewriteIfNeeded(
            data: payload,
            aliasHost: aliasHost
        )
    }
}

enum RemoteLoopbackHTTPResponseRewriter {
    private static let headerDelimiter = Data([0x0d, 0x0a, 0x0d, 0x0a])
    private static let canonicalLoopbackHost = "localhost"

    static func rewriteIfNeeded(data: Data, aliasHost: String) -> Data {
        guard let headerRange = data.range(of: headerDelimiter) else { return data }
        let headerData = Data(data[..<headerRange.upperBound])
        guard let headerText = String(data: headerData, encoding: .utf8) else { return data }

        var lines = headerText.components(separatedBy: "\r\n")
        guard let statusLineIndex = lines.firstIndex(where: { !$0.isEmpty }) else { return data }
        guard lines[statusLineIndex].uppercased().hasPrefix("HTTP/") else { return data }

        for index in (statusLineIndex + 1)..<lines.count where !lines[index].isEmpty {
            lines[index] = rewriteHeaderLine(lines[index], aliasHost: aliasHost)
        }

        let rewrittenHeaderText = lines.joined(separator: "\r\n")
        guard rewrittenHeaderText != headerText else { return data }
        return Data(rewrittenHeaderText.utf8) + data[headerRange.upperBound...]
    }

    private static func rewriteHeaderLine(_ line: String, aliasHost: String) -> String {
        guard let colonIndex = line.firstIndex(of: ":") else { return line }
        let name = line[..<colonIndex].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let valueStart = line.index(after: colonIndex)
        let rawValue = line[valueStart...].trimmingCharacters(in: .whitespacesAndNewlines)

        switch name {
        case "location", "content-location", "origin", "referer", "access-control-allow-origin":
            guard let rewrittenURL = rewriteURLValue(rawValue, aliasHost: aliasHost) else { return line }
            return "\(line[..<valueStart]) \(rewrittenURL)"
        case "set-cookie":
            guard let rewrittenCookie = rewriteCookieValue(rawValue, aliasHost: aliasHost) else { return line }
            return "\(line[..<valueStart]) \(rewrittenCookie)"
        default:
            return line
        }
    }

    private static func rewriteURLValue(_ value: String, aliasHost: String) -> String? {
        var components = URLComponents(string: value)
        guard let host = components?.host,
              BrowserInsecureHTTPSettings.normalizeHost(host) == BrowserInsecureHTTPSettings.normalizeHost(canonicalLoopbackHost) else {
            return nil
        }
        components?.host = aliasHost
        return components?.string
    }

    private static func rewriteCookieValue(_ value: String, aliasHost: String) -> String? {
        let parts = value.split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { return nil }

        var didRewrite = false
        let rewrittenParts = parts.map { part -> String in
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.lowercased().hasPrefix("domain=") else { return part }
            let domainValue = String(trimmed.dropFirst("domain=".count))
            guard BrowserInsecureHTTPSettings.normalizeHost(domainValue) == BrowserInsecureHTTPSettings.normalizeHost(canonicalLoopbackHost) else {
                return part
            }
            didRewrite = true
            let leadingWhitespace = part.prefix { $0.isWhitespace }
            return "\(leadingWhitespace)Domain=\(aliasHost)"
        }

        return didRewrite ? rewrittenParts.joined(separator: ";") : nil
    }
}

enum RemoteProxyStreamEvent {
    case data(Data)
    case eof(Data)
    case error(String)
}

/// The remote side of a proxied connection: the c11 ssh workspace's remote daemon, or a fake in tests.
protocol RemoteProxyStreamTransport: AnyObject {
    func openStream(host: String, port: Int, timeoutMs: Int) throws -> String
    func attachStream(
        streamID: String,
        queue: DispatchQueue,
        onEvent: @escaping (RemoteProxyStreamEvent) -> Void
    ) throws
    func writeStream(streamID: String, data: Data) throws
    func closeStream(streamID: String)
}

/// The client half of a c11 ssh workspace proxy connection, before any byte reaches the remote.
/// SOCKS5 must use username/password (RFC 1929) and HTTP CONNECT must carry Basic
/// `Proxy-Authorization`, both with the broker's credential. Any other local client, including
/// another account on this Mac, is refused before it can name a target.
struct RemoteProxyHandshake {
    static let maxHandshakeBytes = 64 * 1024

    enum Action: Equatable {
        /// Send these bytes and keep reading.
        case reply(Data)
        /// Send these bytes (if any), then close the connection.
        case refuse(Data)
        /// Authenticated: open host:port on the remote, answer with `success` or `failure`,
        /// then forward `pending`.
        case open(host: String, port: Int, success: Data, failure: Data, pending: Data)
    }

    static let socksNoAcceptableMethod = Data([0x05, 0xFF])
    static let socksAuthFailed = Data([0x01, 0x01])
    static let socksAuthSucceeded = Data([0x01, 0x00])

    private enum Phase {
        case undecided
        case socksGreeting
        case socksAuth
        case socksRequest
        case connect
        case done
    }

    private struct SocksRequest {
        let host: String
        let port: Int
        let command: UInt8
        let consumedBytes: Int
    }

    private let credential: BrowserProxyCredential
    private var phase: Phase = .undecided
    private var buffer = Data()

    init(credential: BrowserProxyCredential) {
        self.credential = credential
    }

    var isFinished: Bool { phase == .done }

    /// Feeds client bytes and returns the actions to take, in order. After `.refuse` or `.open`
    /// the handshake is over and ignores further input.
    mutating func consume(_ data: Data) -> [Action] {
        guard phase != .done else { return [] }
        buffer.append(data)
        guard buffer.count <= Self.maxHandshakeBytes else {
            phase = .done
            buffer = Data()
            return [.refuse(Data())]
        }
        var actions: [Action] = []
        while phase != .done, let action = step() {
            actions.append(action)
            switch action {
            case .refuse, .open:
                phase = .done
            case .reply:
                break
            }
        }
        return actions
    }

    private mutating func step() -> Action? {
        switch phase {
        case .undecided:
            guard let first = buffer.first else { return nil }
            phase = first == 0x05 ? .socksGreeting : .connect
            return step()
        case .socksGreeting:
            return socksGreetingStep()
        case .socksAuth:
            return socksAuthStep()
        case .socksRequest:
            return socksRequestStep()
        case .connect:
            return connectStep()
        case .done:
            return nil
        }
    }

    private mutating func socksGreetingStep() -> Action? {
        let bytes = [UInt8](buffer)
        guard bytes.count >= 2 else { return nil }
        let total = 2 + Int(bytes[1])
        guard bytes.count >= total else { return nil }
        let methods = bytes[2..<total]
        buffer = Data(bytes[total...])
        // 0x02 is username/password. No-auth (0x00) is never accepted, even when offered.
        guard methods.contains(0x02) else { return .refuse(Self.socksNoAcceptableMethod) }
        phase = .socksAuth
        return .reply(Data([0x05, 0x02]))
    }

    private mutating func socksAuthStep() -> Action? {
        let bytes = [UInt8](buffer)
        guard bytes.count >= 2 else { return nil }
        guard bytes[0] == 0x01 else { return .refuse(Self.socksAuthFailed) }
        let usernameLength = Int(bytes[1])
        guard bytes.count >= 3 + usernameLength else { return nil }
        let passwordLength = Int(bytes[2 + usernameLength])
        let total = 3 + usernameLength + passwordLength
        guard bytes.count >= total else { return nil }
        let username = Data(bytes[2..<(2 + usernameLength)])
        let password = Data(bytes[(3 + usernameLength)..<total])
        buffer = Data(bytes[total...])
        let usernameMatches = Self.constantTimeEquals(username, Data(credential.username.utf8))
        let passwordMatches = Self.constantTimeEquals(password, Data(credential.password.utf8))
        guard usernameMatches && passwordMatches else { return .refuse(Self.socksAuthFailed) }
        phase = .socksRequest
        return .reply(Self.socksAuthSucceeded)
    }

    private mutating func socksRequestStep() -> Action? {
        let request: SocksRequest
        do {
            guard let parsed = try Self.parseSocksRequest(from: buffer) else { return nil }
            request = parsed
        } catch {
            return .refuse(Data([0x05, 0x01, 0x00, 0x01, 0, 0, 0, 0, 0, 0]))
        }
        let pending = buffer.count > request.consumedBytes
            ? Data(buffer[(buffer.startIndex + request.consumedBytes)...])
            : Data()
        buffer = Data()
        guard request.command == 0x01 else {
            return .refuse(Data([0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0]))
        }
        return .open(
            host: request.host,
            port: request.port,
            success: Data([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]),
            failure: Data([0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0]),
            pending: pending
        )
    }

    private mutating func connectStep() -> Action? {
        let marker = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let headerRange = buffer.range(of: marker) else { return nil }

        let headerData = Data(buffer[..<headerRange.upperBound])
        let pending = headerRange.upperBound < buffer.endIndex
            ? Data(buffer[headerRange.upperBound...])
            : Data()
        buffer = Data()
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .refuse(Self.httpResponse(status: "400 Bad Request"))
        }

        let headerLines = headerText.components(separatedBy: "\r\n")
        let firstLine = headerLines.first ?? ""
        let parts = firstLine.split(whereSeparator: \.isWhitespace).map(String.init)
        guard parts.count >= 2, parts[0].uppercased() == "CONNECT" else {
            return .refuse(Self.httpResponse(status: "400 Bad Request"))
        }
        guard Self.hasProxyAuthorization(headerLines.dropFirst(), credential: credential) else {
            return .refuse(Self.proxyAuthenticationRequiredResponse)
        }
        guard let (host, port) = Self.parseConnectAuthority(parts[1]) else {
            return .refuse(Self.httpResponse(status: "400 Bad Request"))
        }
        return .open(
            host: host,
            port: port,
            success: Self.httpResponse(status: "200 Connection Established", closeAfterResponse: false),
            failure: Self.httpResponse(status: "502 Bad Gateway", closeAfterResponse: true),
            pending: pending
        )
    }

    static let proxyAuthenticationRequiredResponse = Data(
        ("HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Agent: cmux\r\n" +
            "Proxy-Authenticate: Basic realm=\"c11\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").utf8
    )

    private static func hasProxyAuthorization<Lines: Sequence>(
        _ headerLines: Lines,
        credential: BrowserProxyCredential
    ) -> Bool where Lines.Element == String {
        let expected = Data("\(credential.username):\(credential.password)".utf8)
        var matched = false
        for line in headerLines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard name == "proxy-authorization" else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let fields = value.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count == 2, fields[0].lowercased() == "basic",
                  let decoded = Data(base64Encoded: fields[1].trimmingCharacters(in: .whitespaces)) else {
                continue
            }
            if constantTimeEquals(decoded, expected) {
                matched = true
            }
        }
        return matched
    }

    static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        let left = [UInt8](lhs)
        let right = [UInt8](rhs)
        var difference: UInt8 = left.count == right.count ? 0 : 1
        for index in 0..<max(left.count, right.count) {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            difference |= a ^ b
        }
        return difference == 0
    }

    private static func parseSocksRequest(from data: Data) throws -> SocksRequest? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return nil }
        guard bytes[0] == 0x05 else {
            throw NSError(domain: "cmux.remote.proxy", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid SOCKS version"])
        }

        let command = bytes[1]
        let addressType = bytes[3]
        var cursor = 4
        let host: String

        switch addressType {
        case 0x01:
            guard bytes.count >= cursor + 4 + 2 else { return nil }
            let octets = bytes[cursor..<(cursor + 4)].map { String($0) }
            host = octets.joined(separator: ".")
            cursor += 4

        case 0x03:
            guard bytes.count >= cursor + 1 else { return nil }
            let length = Int(bytes[cursor])
            cursor += 1
            guard bytes.count >= cursor + length + 2 else { return nil }
            let hostData = Data(bytes[cursor..<(cursor + length)])
            host = String(data: hostData, encoding: .utf8) ?? ""
            cursor += length

        case 0x04:
            guard bytes.count >= cursor + 16 + 2 else { return nil }
            var address = in6_addr()
            withUnsafeMutableBytes(of: &address) { target in
                for i in 0..<16 {
                    target[i] = bytes[cursor + i]
                }
            }
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let pointer = withUnsafePointer(to: &address) {
                inet_ntop(AF_INET6, UnsafeRawPointer($0), &text, socklen_t(INET6_ADDRSTRLEN))
            }
            host = pointer != nil ? String(cString: text) : ""
            cursor += 16

        default:
            throw NSError(domain: "cmux.remote.proxy", code: 2, userInfo: [NSLocalizedDescriptionKey: "invalid SOCKS address type"])
        }

        guard !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(domain: "cmux.remote.proxy", code: 3, userInfo: [NSLocalizedDescriptionKey: "empty SOCKS host"])
        }
        guard bytes.count >= cursor + 2 else { return nil }
        let port = Int(UInt16(bytes[cursor]) << 8 | UInt16(bytes[cursor + 1]))
        cursor += 2

        guard port > 0 && port <= 65535 else {
            throw NSError(domain: "cmux.remote.proxy", code: 4, userInfo: [NSLocalizedDescriptionKey: "invalid SOCKS port"])
        }

        return SocksRequest(host: host, port: port, command: command, consumedBytes: cursor)
    }

    private static func parseConnectAuthority(_ authority: String) -> (host: String, port: Int)? {
        let trimmed = authority.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("[") {
            guard let closing = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closing])
            let portStart = trimmed.index(after: closing)
            guard portStart < trimmed.endIndex, trimmed[portStart] == ":" else { return nil }
            let portString = String(trimmed[trimmed.index(after: portStart)...])
            guard let port = Int(portString), port > 0, port <= 65535 else { return nil }
            return (host, port)
        }

        guard let colon = trimmed.lastIndex(of: ":") else { return nil }
        let host = String(trimmed[..<colon])
        let portString = String(trimmed[trimmed.index(after: colon)...])
        guard !host.isEmpty else { return nil }
        guard let port = Int(portString), port > 0, port <= 65535 else { return nil }
        return (host, port)
    }

    static func httpResponse(status: String, closeAfterResponse: Bool = true) -> Data {
        var text = "HTTP/1.1 \(status)\r\nProxy-Agent: cmux\r\n"
        if closeAfterResponse {
            text += "Connection: close\r\n"
        }
        text += "\r\n"
        return Data(text.utf8)
    }
}

/// One client connection to a c11 ssh workspace's loopback proxy.
final class WorkspaceRemoteProxySession {
    private static let remoteLoopbackProxyAliasHost = "c11-loopback.localtest.me"

    let id = UUID()

    private let connection: NWConnection
    private let transport: any RemoteProxyStreamTransport
    private let queue: DispatchQueue
    private let onClose: (UUID) -> Void

    private var isClosed = false
    private var handshake: RemoteProxyHandshake
    private var streamID: String?
    private var localInputEOF = false
    private var rewritesLoopbackHTTPHeaders = false
    private var loopbackRequestHeaderRewriter: RemoteLoopbackHTTPRequestStreamRewriter?
    private var pendingRemoteHTTPHeaderBytes = Data()
    private var hasForwardedRemoteHTTPHeaders = false

    init(
        connection: NWConnection,
        transport: any RemoteProxyStreamTransport,
        credential: BrowserProxyCredential,
        queue: DispatchQueue,
        onClose: @escaping (UUID) -> Void
    ) {
        self.connection = connection
        self.transport = transport
        self.handshake = RemoteProxyHandshake(credential: credential)
        self.queue = queue
        self.onClose = onClose
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed(let error):
                self.close(reason: "proxy client connection failed: \(error)")
            case .cancelled:
                self.close(reason: nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNext()
    }

    func stop() {
        close(reason: nil)
    }

    private func receiveNext() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }

            if let data, !data.isEmpty {
                if self.streamID == nil {
                    self.processHandshake(data)
                } else {
                    self.forwardToRemote(data, eof: isComplete)
                }
            }

            if isComplete {
                // Treat local EOF as a half-close: keep remote read loop alive so we can
                // drain upstream response bytes (for example curl closing write-side after
                // sending an HTTP request through SOCKS/CONNECT).
                self.localInputEOF = true
                if self.streamID != nil, data?.isEmpty ?? true {
                    self.forwardToRemote(Data(), eof: true, allowAfterEOF: true)
                }
                if self.streamID == nil {
                    self.close(reason: nil)
                }
                return
            }
            if let error {
                self.close(reason: "proxy client receive error: \(error)")
                return
            }

            self.receiveNext()
        }
    }

    private func processHandshake(_ data: Data) {
        guard !isClosed, !handshake.isFinished else { return }
        for action in handshake.consume(data) {
            switch action {
            case .reply(let bytes):
                sendLocal(bytes)
            case .refuse(let bytes):
                if bytes.isEmpty {
                    close(reason: "proxy handshake refused")
                } else {
                    sendAndClose(bytes)
                }
                return
            case .open(let host, let port, let success, let failure, let pending):
                openRemoteStream(
                    host: host,
                    port: port,
                    successResponse: success,
                    failureResponse: failure,
                    pendingPayload: pending
                )
                return
            }
        }
    }

    private func openRemoteStream(
        host: String,
        port: Int,
        successResponse: Data,
        failureResponse: Data,
        pendingPayload: Data
    ) {
        guard !isClosed else { return }
        do {
            rewritesLoopbackHTTPHeaders =
                BrowserInsecureHTTPSettings.normalizeHost(host)
                == BrowserInsecureHTTPSettings.normalizeHost(Self.remoteLoopbackProxyAliasHost)
            loopbackRequestHeaderRewriter = rewritesLoopbackHTTPHeaders
                ? RemoteLoopbackHTTPRequestStreamRewriter(aliasHost: Self.remoteLoopbackProxyAliasHost)
                : nil
            pendingRemoteHTTPHeaderBytes = Data()
            hasForwardedRemoteHTTPHeaders = false
            let targetHost = Self.normalizedProxyTargetHost(host)
            let streamID = try transport.openStream(host: targetHost, port: port, timeoutMs: 10000)
            self.streamID = streamID
            try transport.attachStream(streamID: streamID, queue: queue) { [weak self] event in
                self?.handleRemoteStreamEvent(streamID: streamID, event: event)
            }
            connection.send(content: successResponse, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error {
                    self.close(reason: "proxy client send error: \(error)")
                    return
                }
                if !pendingPayload.isEmpty {
                    self.forwardToRemote(pendingPayload, allowAfterEOF: true)
                }
            })
        } catch {
            sendAndClose(failureResponse)
        }
    }

    private func forwardToRemote(_ data: Data, eof: Bool = false, allowAfterEOF: Bool = false) {
        guard !isClosed else { return }
        guard !localInputEOF || allowAfterEOF else { return }
        guard let streamID else { return }
        do {
            let outgoingData: Data
            if rewritesLoopbackHTTPHeaders {
                outgoingData = loopbackRequestHeaderRewriter?.rewriteNextChunk(data, eof: eof) ?? data
            } else {
                outgoingData = data
            }
            guard !outgoingData.isEmpty else { return }
            try transport.writeStream(streamID: streamID, data: outgoingData)
        } catch {
            close(reason: "proxy.write failed: \(error.localizedDescription)")
        }
    }

    private func handleRemoteStreamEvent(
        streamID: String,
        event: RemoteProxyStreamEvent
    ) {
        guard !isClosed else { return }
        guard self.streamID == streamID else { return }

        switch event {
        case .data(let data):
            forwardRemotePayloadToLocal(data, eof: false)

        case .eof(let data):
            forwardRemotePayloadToLocal(data, eof: true)

        case .error(let detail):
            close(reason: "proxy.stream failed: \(detail)")
        }
    }

    private func forwardRemotePayloadToLocal(_ data: Data, eof: Bool) {
        let localData = rewriteRemoteResponseIfNeeded(data, eof: eof)
        if !localData.isEmpty {
            connection.send(content: localData, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if let error {
                    self.close(reason: "proxy client send error: \(error)")
                    return
                }
                if eof {
                    self.close(reason: nil)
                }
            })
            return
        }

        if eof {
            // The daemon sends its last data and then an empty EOF back to back. Close only once
            // every queued send is processed: NWConnection.cancel() drops sends still in flight.
            connection.send(
                content: nil,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { [weak self] _ in
                    self?.close(reason: nil)
                }
            )
        }
    }

    private func rewriteRemoteResponseIfNeeded(_ data: Data, eof: Bool) -> Data {
        guard rewritesLoopbackHTTPHeaders else { return data }
        guard !data.isEmpty else { return data }
        guard !hasForwardedRemoteHTTPHeaders else { return data }

        pendingRemoteHTTPHeaderBytes.append(data)
        let marker = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard pendingRemoteHTTPHeaderBytes.range(of: marker) != nil else {
            guard eof else { return Data() }
            hasForwardedRemoteHTTPHeaders = true
            let payload = pendingRemoteHTTPHeaderBytes
            pendingRemoteHTTPHeaderBytes = Data()
            return payload
        }

        hasForwardedRemoteHTTPHeaders = true
        let payload = pendingRemoteHTTPHeaderBytes
        pendingRemoteHTTPHeaderBytes = Data()
        return RemoteLoopbackHTTPResponseRewriter.rewriteIfNeeded(
            data: payload,
            aliasHost: Self.remoteLoopbackProxyAliasHost
        )
    }

    private func close(reason: String?) {
        guard !isClosed else { return }
        isClosed = true

        let streamID = self.streamID
        self.streamID = nil

        if let streamID {
            transport.closeStream(streamID: streamID)
        }
        connection.cancel()
        onClose(id)
    }

    private func sendLocal(_ data: Data) {
        guard !isClosed else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if let error {
                self.close(reason: "proxy client send error: \(error)")
            }
        })
    }

    private func sendAndClose(_ data: Data) {
        guard !isClosed else { return }
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.close(reason: nil)
        })
    }

    private static func normalizedProxyTargetHost(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = trimmed
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            .lowercased()
        // BrowserPanel rewrites loopback URLs to this alias so proxy routing works.
        // Resolve it back to true loopback before dialing from the remote daemon.
        if normalized == remoteLoopbackProxyAliasHost {
            return "127.0.0.1"
        }
        return host
    }
}

private final class WorkspaceRemoteDaemonProxyTunnel {
    private let configuration: WorkspaceRemoteConfiguration
    private let remotePath: String
    private let localPort: Int
    private let credential: BrowserProxyCredential
    private let onFatalError: (String) -> Void
    private let queue = DispatchQueue(label: "com.stage11.c11.remote-ssh.daemon-tunnel.\(UUID().uuidString)", qos: .utility)

    private var listener: NWListener?
    private var rpcClient: WorkspaceRemoteDaemonRPCClient?
    private var sessions: [UUID: WorkspaceRemoteProxySession] = [:]
    private var isStopped = false

    init(
        configuration: WorkspaceRemoteConfiguration,
        remotePath: String,
        localPort: Int,
        credential: BrowserProxyCredential,
        onFatalError: @escaping (String) -> Void
    ) {
        self.configuration = configuration
        self.remotePath = remotePath
        self.localPort = localPort
        self.credential = credential
        self.onFatalError = onFatalError
    }

    func start() throws {
        var capturedError: Error?
        queue.sync {
            guard !isStopped else {
                capturedError = NSError(domain: "cmux.remote.proxy", code: 20, userInfo: [
                    NSLocalizedDescriptionKey: "proxy tunnel already stopped",
                ])
                return
            }
            do {
                let client = WorkspaceRemoteDaemonRPCClient(
                    configuration: configuration,
                    remotePath: remotePath
                ) { [weak self] detail in
                    self?.queue.async {
                        self?.failLocked("Remote daemon transport failed: \(detail)")
                    }
                }
                try client.start()

                let listener = try Self.makeLoopbackListener(port: localPort)
                listener.newConnectionHandler = { [weak self] connection in
                    self?.queue.async {
                        self?.acceptConnectionLocked(connection)
                    }
                }
                listener.stateUpdateHandler = { [weak self] state in
                    self?.queue.async {
                        self?.handleListenerStateLocked(state)
                    }
                }

                self.rpcClient = client
                self.listener = listener
                listener.start(queue: queue)
            } catch {
                capturedError = error
                stopLocked(notify: false)
            }
        }
        if let capturedError {
            throw capturedError
        }
    }

    func stop() {
        queue.sync {
            stopLocked(notify: false)
        }
    }

    private func handleListenerStateLocked(_ state: NWListener.State) {
        guard !isStopped else { return }
        switch state {
        case .failed(let error):
            failLocked("Local proxy listener failed: \(error)")
        default:
            break
        }
    }

    private func acceptConnectionLocked(_ connection: NWConnection) {
        guard !isStopped else {
            connection.cancel()
            return
        }
        guard let rpcClient else {
            connection.cancel()
            return
        }

        let session = WorkspaceRemoteProxySession(
            connection: connection,
            transport: rpcClient,
            credential: credential,
            queue: queue
        ) { [weak self] id in
            self?.queue.async {
                self?.sessions.removeValue(forKey: id)
            }
        }
        sessions[session.id] = session
        session.start()
    }

    private func failLocked(_ detail: String) {
        guard !isStopped else { return }
        stopLocked(notify: false)
        onFatalError(detail)
    }

    private func stopLocked(notify: Bool) {
        guard !isStopped else { return }
        isStopped = true

        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil

        let activeSessions = sessions.values
        sessions.removeAll()
        for session in activeSessions {
            session.stop()
        }

        rpcClient?.stop()
        rpcClient = nil
    }

    private static func makeLoopbackListener(port: Int) throws -> NWListener {
        guard let localPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw NSError(domain: "cmux.remote.proxy", code: 21, userInfo: [
                NSLocalizedDescriptionKey: "invalid local proxy port \(port)",
            ])
        }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"), port: localPort)
        return try NWListener(using: parameters)
    }
}

private final class WorkspaceRemoteProxyBroker {
    enum Update {
        case connecting
        case ready(BrowserProxyEndpoint)
        case error(String)
    }

    final class Lease {
        private let key: String
        private let subscriberID: UUID
        private weak var broker: WorkspaceRemoteProxyBroker?
        private var isReleased = false

        fileprivate init(key: String, subscriberID: UUID, broker: WorkspaceRemoteProxyBroker) {
            self.key = key
            self.subscriberID = subscriberID
            self.broker = broker
        }

        func release() {
            guard !isReleased else { return }
            isReleased = true
            broker?.release(key: key, subscriberID: subscriberID)
        }

        deinit {
            release()
        }
    }

    private final class Entry {
        let configuration: WorkspaceRemoteConfiguration
        var remotePath: String
        var tunnel: WorkspaceRemoteDaemonProxyTunnel?
        var endpoint: BrowserProxyEndpoint?
        var restartWorkItem: DispatchWorkItem?
        var subscribers: [UUID: (Update) -> Void] = [:]

        init(configuration: WorkspaceRemoteConfiguration, remotePath: String) {
            self.configuration = configuration
            self.remotePath = remotePath
        }
    }

    static let shared = WorkspaceRemoteProxyBroker()

    private let queue = DispatchQueue(label: "com.stage11.c11.remote-ssh.proxy-broker", qos: .utility)
    private var entries: [String: Entry] = [:]

    func acquire(
        configuration: WorkspaceRemoteConfiguration,
        remotePath: String,
        onUpdate: @escaping (Update) -> Void
    ) -> Lease {
        queue.sync {
            let key = Self.transportKey(for: configuration)
            let subscriberID = UUID()
            let entry: Entry
            if let existing = entries[key] {
                entry = existing
                if existing.remotePath != remotePath {
                    existing.remotePath = remotePath
                    if existing.tunnel != nil {
                        stopEntryRuntimeLocked(existing)
                        notifyLocked(existing, update: .connecting)
                    }
                }
            } else {
                entry = Entry(configuration: configuration, remotePath: remotePath)
                entries[key] = entry
            }

            entry.subscribers[subscriberID] = onUpdate
            if let endpoint = entry.endpoint {
                onUpdate(.ready(endpoint))
            } else {
                onUpdate(.connecting)
            }

            if entry.tunnel == nil, entry.restartWorkItem == nil {
                startEntryLocked(key: key, entry: entry)
            }

            return Lease(key: key, subscriberID: subscriberID, broker: self)
        }
    }

    private func release(key: String, subscriberID: UUID) {
        queue.async { [weak self] in
            guard let self, let entry = self.entries[key] else { return }
            entry.subscribers.removeValue(forKey: subscriberID)
            guard entry.subscribers.isEmpty else { return }
            self.teardownEntryLocked(key: key, entry: entry)
        }
    }

    private func startEntryLocked(key: String, entry: Entry) {
        entry.restartWorkItem?.cancel()
        entry.restartWorkItem = nil

        let localPort: Int
        if let forcedLocalPort = entry.configuration.localProxyPort {
            // Internal deterministic test hook used by docker regressions to force bind conflicts.
            localPort = forcedLocalPort
        } else {
            guard let allocatedPort = Self.allocateLoopbackPort() else {
                notifyLocked(
                    entry,
                    update: .error("Failed to allocate local proxy port\(Self.retrySuffix(delay: 3.0))")
                )
                scheduleRestartLocked(key: key, entry: entry, delay: 3.0)
                return
            }
            localPort = allocatedPort
        }

        do {
            // A fresh credential on every start: one sent to a port c11 no longer holds is
            // useless against the next broker.
            let credential = BrowserProxyCredential.generate()
            let tunnel = WorkspaceRemoteDaemonProxyTunnel(
                configuration: entry.configuration,
                remotePath: entry.remotePath,
                localPort: localPort,
                credential: credential
            ) { [weak self] detail in
                self?.queue.async {
                    self?.handleTunnelFailureLocked(key: key, detail: detail)
                }
            }
            try tunnel.start()
            entry.tunnel = tunnel
            let endpoint = BrowserProxyEndpoint(host: "127.0.0.1", port: localPort, credential: credential)
            entry.endpoint = endpoint
            notifyLocked(entry, update: .ready(endpoint))
        } catch {
            stopEntryRuntimeLocked(entry)
            let detail = "Failed to start local daemon proxy: \(error.localizedDescription)"
            notifyLocked(entry, update: .error("\(detail)\(Self.retrySuffix(delay: 3.0))"))
            scheduleRestartLocked(key: key, entry: entry, delay: 3.0)
        }
    }

    private func handleTunnelFailureLocked(key: String, detail: String) {
        guard let entry = entries[key], entry.tunnel != nil else { return }
        stopEntryRuntimeLocked(entry)
        notifyLocked(entry, update: .error("\(detail)\(Self.retrySuffix(delay: 3.0))"))
        scheduleRestartLocked(key: key, entry: entry, delay: 3.0)
    }

    private func scheduleRestartLocked(key: String, entry: Entry, delay: TimeInterval) {
        guard !entry.subscribers.isEmpty else {
            teardownEntryLocked(key: key, entry: entry)
            return
        }
        guard entry.restartWorkItem == nil else { return }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, let currentEntry = self.entries[key] else { return }
            currentEntry.restartWorkItem = nil
            guard !currentEntry.subscribers.isEmpty else {
                self.teardownEntryLocked(key: key, entry: currentEntry)
                return
            }
            self.notifyLocked(currentEntry, update: .connecting)
            self.startEntryLocked(key: key, entry: currentEntry)
        }

        entry.restartWorkItem = workItem
        queue.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func teardownEntryLocked(key: String, entry: Entry) {
        entry.restartWorkItem?.cancel()
        entry.restartWorkItem = nil
        stopEntryRuntimeLocked(entry)
        entries.removeValue(forKey: key)
    }

    private func stopEntryRuntimeLocked(_ entry: Entry) {
        entry.tunnel?.stop()
        entry.tunnel = nil
        entry.endpoint = nil
    }

    private func notifyLocked(_ entry: Entry, update: Update) {
        for callback in entry.subscribers.values {
            callback(update)
        }
    }

    private static func transportKey(for configuration: WorkspaceRemoteConfiguration) -> String {
        configuration.proxyBrokerTransportKey
    }

    private static func allocateLoopbackPort() -> Int? {
        for _ in 0..<8 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            defer { close(fd) }

            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(0)
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    bind(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindResult == 0 else { continue }

            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                    getsockname(fd, sockaddrPtr, &len)
                }
            }
            guard nameResult == 0 else { continue }

            let port = Int(UInt16(bigEndian: bound.sin_port))
            if port > 0 && port <= 65535 {
                return port
            }
        }
        return nil
    }

    private static func retrySuffix(delay: TimeInterval) -> String {
        let seconds = max(1, Int(delay.rounded()))
        return " (retry in \(seconds)s)"
    }
}

// Kept as a refusing compatibility endpoint; this version never starts a relay listener.
final class WorkspaceRemoteCLIRelayServer {
    final class Session {
        private enum Phase {
            case awaitingAuth
            case awaitingCommand
            case closed
        }

        private let connection: NWConnection
        private let relayID: String
        private let relayToken: Data
        private let queue: DispatchQueue
        private let onClose: () -> Void
        private let challengeProtocol = "cmux-relay-auth"
        private let challengeVersion = 1
        private let minimumFailureDelay: TimeInterval = 0.05
        private let maximumFrameBytes = 16 * 1024

        private var buffer = Data()
        private var phase: Phase = .awaitingAuth
        private var challengeNonce = ""
        private var challengeSentAt = Date()
        private var isClosed = false

        init(
            connection: NWConnection,
            relayID: String,
            relayToken: Data,
            queue: DispatchQueue,
            onClose: @escaping () -> Void
        ) {
            self.connection = connection
            self.relayID = relayID
            self.relayToken = relayToken
            self.queue = queue
            self.onClose = onClose
        }

        func start() {
            connection.stateUpdateHandler = { [weak self] state in
                self?.queue.async {
                    self?.handleState(state)
                }
            }
            connection.start(queue: queue)
        }

        func stop() {
            close()
        }

        private func handleState(_ state: NWConnection.State) {
            guard !isClosed else { return }
            switch state {
            case .ready:
                sendChallenge()
                receive()
            case .failed, .cancelled:
                close()
            default:
                break
            }
        }

        private func sendChallenge() {
            challengeSentAt = Date()
            challengeNonce = Self.randomHex(byteCount: 16)
            let challenge: [String: Any] = [
                "protocol": challengeProtocol,
                "version": challengeVersion,
                "relay_id": relayID,
                "nonce": challengeNonce,
            ]
            sendJSONLine(challenge) { _ in }
        }

        private func receive() {
            guard !isClosed else { return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximumFrameBytes) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                self.queue.async {
                    if error != nil {
                        self.close()
                        return
                    }
                    if let data, !data.isEmpty {
                        self.buffer.append(data)
                        if self.buffer.count > self.maximumFrameBytes {
                            self.sendFailureAndClose()
                            return
                        }
                        self.processBufferedLines()
                    }
                    if isComplete {
                        self.close()
                        return
                    }
                    if !self.isClosed {
                        self.receive()
                    }
                }
            }
        }

        private func processBufferedLines() {
            while let newlineIndex = buffer.firstIndex(of: 0x0A), !isClosed {
                let lineData = buffer.prefix(upTo: newlineIndex)
                buffer.removeSubrange(...newlineIndex)
                let line = String(data: lineData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                switch phase {
                case .awaitingAuth:
                    handleAuthLine(line)
                case .awaitingCommand:
                    handleCommandLine(Data(lineData) + Data([0x0A]))
                case .closed:
                    return
                }
            }
        }

        private func handleAuthLine(_ line: String) {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let receivedRelayID = object["relay_id"] as? String,
                  receivedRelayID == relayID,
                  let macHex = object["mac"] as? String,
                  let receivedMAC = Self.hexData(from: macHex)
            else {
                sendFailureAndClose()
                return
            }

            let message = Self.authMessage(relayID: relayID, nonce: challengeNonce, version: challengeVersion)
            let expectedMAC = Self.authMAC(token: relayToken, message: message)
            guard Self.constantTimeEqual(receivedMAC, expectedMAC) else {
                sendFailureAndClose()
                return
            }

            phase = .awaitingCommand
            sendJSONLine(["ok": true]) { [weak self] _ in
                self?.queue.async {
                    self?.processBufferedLines()
                }
            }
        }

        private func handleCommandLine(_ commandLine: Data) {
            // Authentication never enables remote commands in this version.
            phase = .closed
            sendJSONLine([
                "ok": false,
                "error": [
                    "code": "remote_commands_disabled",
                    "message": "c11 commands are not available over c11 ssh in this version",
                ],
            ]) { [weak self] _ in
                self?.queue.async { self?.close() }
            }
        }

        private func sendFailureAndClose() {
            let elapsed = Date().timeIntervalSince(challengeSentAt)
            let delay = max(0, minimumFailureDelay - elapsed)
            phase = .closed
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.sendJSONLine(["ok": false]) { [weak self] _ in
                    self?.queue.async {
                        self?.close()
                    }
                }
            }
        }

        private func sendJSONLine(_ object: [String: Any], completion: @escaping (NWError?) -> Void) {
            guard !isClosed else {
                completion(nil)
                return
            }
            guard let payload = try? JSONSerialization.data(withJSONObject: object) else {
                completion(nil)
                return
            }
            connection.send(content: payload + Data([0x0A]), completion: .contentProcessed(completion))
        }

        private func close() {
            guard !isClosed else { return }
            isClosed = true
            phase = .closed
            connection.stateUpdateHandler = nil
            connection.cancel()
            onClose()
        }

        private static func authMessage(relayID: String, nonce: String, version: Int) -> Data {
            Data("relay_id=\(relayID)\nnonce=\(nonce)\nversion=\(version)".utf8)
        }

        private static func authMAC(token: Data, message: Data) -> Data {
            let key = SymmetricKey(data: token)
            let code = HMAC<SHA256>.authenticationCode(for: message, using: key)
            return Data(code)
        }

        private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
            guard lhs.count == rhs.count else { return false }
            var diff: UInt8 = 0
            for index in lhs.indices {
                diff |= lhs[index] ^ rhs[index]
            }
            return diff == 0
        }

        fileprivate static func hexData(from string: String) -> Data? {
            let normalized = string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard normalized.count.isMultiple(of: 2), !normalized.isEmpty else { return nil }
            var data = Data(capacity: normalized.count / 2)
            var cursor = normalized.startIndex
            while cursor < normalized.endIndex {
                let next = normalized.index(cursor, offsetBy: 2)
                guard let byte = UInt8(normalized[cursor..<next], radix: 16) else { return nil }
                data.append(byte)
                cursor = next
            }
            return data
        }

        private static func randomHex(byteCount: Int) -> String {
            var bytes = [UInt8](repeating: 0, count: byteCount)
            _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            return bytes.map { String(format: "%02x", $0) }.joined()
        }

    }

    func start() throws -> Int {
        throw NSError(domain: "c11.remote.relay", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "c11 commands are not available over c11 ssh in this version",
        ])
    }
}

final class WorkspaceRemoteSessionController {
    private struct CommandResult {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private struct RemotePlatform {
        let goOS: String
        let goArch: String
    }

    private struct RemoteBootstrapState {
        let platform: RemotePlatform
        let binaryExists: Bool
    }

    private struct DaemonHello {
        let name: String
        let version: String
        let capabilities: [String]
        let remotePath: String
    }

    private let queue = DispatchQueue(label: "com.stage11.c11.remote-ssh.\(UUID().uuidString)", qos: .utility)
    private let queueKey = DispatchSpecificKey<Void>()
    private weak var workspace: Workspace?
    private let configuration: WorkspaceRemoteConfiguration
    private let controllerID: UUID

    private var isStopping = false
    private var proxyLease: WorkspaceRemoteProxyBroker.Lease?
    private var proxyEndpoint: BrowserProxyEndpoint?
    private var daemonReady = false
    private var daemonBootstrapVersion: String?
    private var daemonRemotePath: String?
    private var reconnectRetryCount = 0
    private var reconnectWorkItem: DispatchWorkItem?
    private var heartbeatCount: Int = 0
    private var connectionAttemptStartedAt: Date?


    init(workspace: Workspace, configuration: WorkspaceRemoteConfiguration, controllerID: UUID) {
        self.workspace = workspace
        self.configuration = configuration
        self.controllerID = controllerID
        queue.setSpecific(key: queueKey, value: ())
    }

    func start() {
        debugLog("remote.session.start \(debugConfigSummary())")
        queue.async { [weak self] in
            guard let self else { return }
            guard !self.isStopping else { return }
            self.beginConnectionAttemptLocked()
        }
    }

    func stop() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopAllLocked()
            return
        }
        queue.async { [self] in
            stopAllLocked()
        }
    }

    private func stopAllLocked() {
        debugLog("remote.session.stop \(debugConfigSummary())")
        isStopping = true
        reconnectWorkItem?.cancel()
        reconnectWorkItem = nil
        reconnectRetryCount = 0

        proxyLease?.release()
        proxyLease = nil
        proxyEndpoint = nil
        daemonReady = false
        daemonBootstrapVersion = nil
        daemonRemotePath = nil
        publishProxyEndpoint(nil)
        publishPortsSnapshotLocked()
    }

    private func beginConnectionAttemptLocked() {
        guard !isStopping else { return }

        connectionAttemptStartedAt = Date()
        debugLog("remote.session.connect.begin retry=\(reconnectRetryCount) \(debugConfigSummary())")
        reconnectWorkItem = nil
        let connectDetail: String
        let bootstrapDetail: String
        if reconnectRetryCount > 0 {
            connectDetail = "Reconnecting to \(configuration.displayTarget) (retry \(reconnectRetryCount))"
            bootstrapDetail = "Bootstrapping remote daemon on \(configuration.displayTarget) (retry \(reconnectRetryCount))"
        } else {
            connectDetail = "Connecting to \(configuration.displayTarget)"
            bootstrapDetail = "Bootstrapping remote daemon on \(configuration.displayTarget)"
        }
        publishState(.connecting, detail: connectDetail)
        publishDaemonStatus(.bootstrapping, detail: bootstrapDetail)
        do {
            let hello = try bootstrapDaemonLocked()
            guard hello.capabilities.contains(WorkspaceRemoteDaemonRPCClient.requiredProxyStreamCapability) else {
                throw NSError(domain: "cmux.remote.daemon", code: 43, userInfo: [
                    NSLocalizedDescriptionKey: "remote daemon missing required capability \(WorkspaceRemoteDaemonRPCClient.requiredProxyStreamCapability)",
                ])
            }
            daemonReady = true
            daemonBootstrapVersion = hello.version
            daemonRemotePath = hello.remotePath
            publishDaemonStatus(
                .ready,
                detail: "Remote daemon ready",
                version: hello.version,
                name: hello.name,
                capabilities: hello.capabilities,
                remotePath: hello.remotePath
            )
            recordHeartbeatActivityLocked()
            startProxyLocked()
        } catch {
            daemonReady = false
            daemonBootstrapVersion = nil
            daemonRemotePath = nil
            let nextRetry = scheduleReconnectLocked(delay: 4.0)
            let retrySuffix = Self.retrySuffix(retry: nextRetry, delay: 4.0)
            let detail = "Remote daemon bootstrap failed: \(error.localizedDescription)\(retrySuffix)"
            publishDaemonStatus(.error, detail: detail)
            publishState(.error, detail: detail)
        }
    }

    private func startProxyLocked() {
        guard !isStopping else { return }
        guard daemonReady else { return }
        guard proxyLease == nil else { return }
        guard let remotePath = daemonRemotePath,
              !remotePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let nextRetry = scheduleReconnectLocked(delay: 4.0)
            let retrySuffix = Self.retrySuffix(retry: nextRetry, delay: 4.0)
            let detail = "Remote daemon did not provide a valid remote path\(retrySuffix)"
            publishDaemonStatus(.error, detail: detail)
            publishState(.error, detail: detail)
            return
        }

        let lease = WorkspaceRemoteProxyBroker.shared.acquire(
            configuration: configuration,
            remotePath: remotePath
        ) { [weak self] update in
            self?.queue.async {
                self?.handleProxyBrokerUpdateLocked(update)
            }
        }
        proxyLease = lease
    }

    private func handleProxyBrokerUpdateLocked(_ update: WorkspaceRemoteProxyBroker.Update) {
        guard !isStopping else { return }
        switch update {
        case .connecting:
            debugLog("remote.proxy.connecting \(debugConfigSummary())")
            if proxyEndpoint == nil {
                publishState(.connecting, detail: "Connecting to \(configuration.displayTarget)")
            }
        case .ready(let endpoint):
            debugLog("remote.proxy.ready host=\(endpoint.host) port=\(endpoint.port) \(debugConfigSummary())")
            reconnectWorkItem?.cancel()
            reconnectWorkItem = nil
            reconnectRetryCount = 0
            guard proxyEndpoint != endpoint else {
                recordHeartbeatActivityLocked()
                return
            }
            proxyEndpoint = endpoint
            publishProxyEndpoint(endpoint)
            publishPortsSnapshotLocked()
            publishState(
                .connected,
                detail: "Connected to \(configuration.displayTarget) via shared local proxy \(endpoint.host):\(endpoint.port)"
            )
            recordHeartbeatActivityLocked()
        case .error(let detail):
            debugLog("remote.proxy.error detail=\(detail) \(debugConfigSummary())")
            proxyEndpoint = nil
            publishProxyEndpoint(nil)
            publishPortsSnapshotLocked()
            publishState(.error, detail: "Remote proxy to \(configuration.displayTarget) unavailable: \(detail)")
            guard Self.shouldEscalateProxyErrorToBootstrap(detail) else { return }

            proxyLease?.release()
            proxyLease = nil
            daemonReady = false
            daemonBootstrapVersion = nil
            daemonRemotePath = nil

            let nextRetry = scheduleReconnectLocked(delay: 2.0)
            let retrySuffix = Self.retrySuffix(retry: nextRetry, delay: 2.0)
            publishDaemonStatus(
                .error,
                detail: "Remote daemon transport needs re-bootstrap after proxy failure\(retrySuffix)"
            )
        }
    }

    @discardableResult
    private func scheduleReconnectLocked(delay: TimeInterval) -> Int {
        guard !isStopping else { return reconnectRetryCount }
        reconnectWorkItem?.cancel()
        reconnectRetryCount += 1
        let retryNumber = reconnectRetryCount
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconnectWorkItem = nil
            guard !self.isStopping else { return }
            guard self.proxyLease == nil else { return }
            self.beginConnectionAttemptLocked()
        }
        reconnectWorkItem = workItem
        queue.asyncAfter(deadline: .now() + delay, execute: workItem)
        return retryNumber
    }

    private func publishState(_ state: WorkspaceRemoteConnectionState, detail: String?) {
        let controllerID = self.controllerID
        DispatchQueue.main.async { [weak workspace] in
            guard let workspace else { return }
            guard workspace.activeRemoteSessionControllerID == controllerID else { return }
            workspace.applyRemoteConnectionStateUpdate(
                state,
                detail: detail,
                target: workspace.remoteDisplayTarget ?? "remote host"
            )
        }
    }

    private func publishDaemonStatus(
        _ state: WorkspaceRemoteDaemonState,
        detail: String?,
        version: String? = nil,
        name: String? = nil,
        capabilities: [String] = [],
        remotePath: String? = nil
    ) {
        let controllerID = self.controllerID
        let status = WorkspaceRemoteDaemonStatus(
            state: state,
            detail: detail,
            version: version,
            name: name,
            capabilities: capabilities,
            remotePath: remotePath
        )
        DispatchQueue.main.async { [weak workspace] in
            guard let workspace else { return }
            guard workspace.activeRemoteSessionControllerID == controllerID else { return }
            workspace.applyRemoteDaemonStatusUpdate(
                status,
                target: workspace.remoteDisplayTarget ?? "remote host"
            )
        }
    }

    private func publishProxyEndpoint(_ endpoint: BrowserProxyEndpoint?) {
        let controllerID = self.controllerID
        DispatchQueue.main.async { [weak workspace] in
            guard let workspace else { return }
            guard workspace.activeRemoteSessionControllerID == controllerID else { return }
            workspace.applyRemoteProxyEndpointUpdate(endpoint)
        }
    }

    private func publishPortsSnapshotLocked() {
        let controllerID = self.controllerID
        DispatchQueue.main.async { [weak workspace] in
            guard let workspace else { return }
            guard workspace.activeRemoteSessionControllerID == controllerID else { return }
            workspace.applyRemotePortsSnapshot(
                detected: [],
                forwarded: [],
                conflicts: [],
                target: workspace.remoteDisplayTarget ?? "remote host"
            )
        }
    }

    private func recordHeartbeatActivityLocked() {
        heartbeatCount += 1
        publishHeartbeat(count: heartbeatCount, at: Date())
    }

    private func publishHeartbeat(count: Int, at date: Date?) {
        let controllerID = self.controllerID
        DispatchQueue.main.async { [weak workspace] in
            guard let workspace else { return }
            guard workspace.activeRemoteSessionControllerID == controllerID else { return }
            workspace.applyRemoteHeartbeatUpdate(count: count, lastSeenAt: date)
        }
    }

    private static let remotePlatformProbeOSMarker = "__CMUX_REMOTE_OS__="
    private static let remotePlatformProbeArchMarker = "__CMUX_REMOTE_ARCH__="
    private static let remotePlatformProbeExistsMarker = "__CMUX_REMOTE_EXISTS__="

    private func sshCommonArguments(batchMode: Bool) -> [String] {
        let effectiveSSHOptions: [String] = {
            if batchMode {
                return backgroundSSHOptions(configuration.sshOptions)
            }
            return normalizedSSHOptions(configuration.sshOptions)
        }()
        var args: [String] = [
            "-o", "ConnectTimeout=6",
            "-o", "ServerAliveInterval=20",
            "-o", "ServerAliveCountMax=2",
        ]
        if !hasSSHOptionKey(effectiveSSHOptions, key: "StrictHostKeyChecking") {
            args += ["-o", "StrictHostKeyChecking=accept-new"]
        }
        if batchMode {
            args += ["-o", "BatchMode=yes"]
            args += ["-o", "ControlMaster=no"]
        }
        if let port = configuration.port {
            args += ["-p", String(port)]
        }
        if let identityFile = configuration.identityFile,
           !identityFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            args += ["-i", identityFile]
        }
        for option in effectiveSSHOptions {
            args += ["-o", option]
        }
        return args
    }

    private func hasSSHOptionKey(_ options: [String], key: String) -> Bool {
        let loweredKey = key.lowercased()
        for option in options {
            let token = sshOptionKey(option)
            if token == loweredKey {
                return true
            }
        }
        return false
    }

    private func normalizedSSHOptions(_ options: [String]) -> [String] {
        options.compactMap { option in
            let trimmed = option.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return trimmed
        }
    }

    private func backgroundSSHOptions(_ options: [String]) -> [String] {
        let batchSSHControlOptionKeys: Set<String> = [
            "controlmaster",
            "controlpersist",
        ]
        return normalizedSSHOptions(options).filter { option in
            guard let key = sshOptionKey(option) else { return false }
            return !batchSSHControlOptionKeys.contains(key)
        }
    }

    private func sshOptionKey(_ option: String) -> String? {
        let trimmed = option.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed
            .split(whereSeparator: { $0 == "=" || $0.isWhitespace })
            .first
            .map(String.init)?
            .lowercased()
    }

    private func sshExec(arguments: [String], stdin: Data? = nil, timeout: TimeInterval = 15) throws -> CommandResult {
        try runProcess(
            executable: "/usr/bin/ssh",
            arguments: arguments,
            stdin: stdin,
            timeout: timeout
        )
    }

    private func scpExec(arguments: [String], timeout: TimeInterval = 30) throws -> CommandResult {
        try runProcess(
            executable: "/usr/bin/scp",
            arguments: arguments,
            stdin: nil,
            timeout: timeout
        )
    }

    private func runProcess(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        currentDirectory: URL? = nil,
        stdin: Data?,
        timeout: TimeInterval
    ) throws -> CommandResult {
        debugLog(
            "remote.proc.start exec=\(URL(fileURLWithPath: executable).lastPathComponent) " +
            "timeout=\(Int(timeout)) args=\(debugShellCommand(executable: executable, arguments: arguments))"
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment ?? WorkspaceRemoteSSHEnvironment.current()
        if let currentDirectory {
            process.currentDirectoryURL = currentDirectory
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        if stdin != nil {
            process.standardInput = Pipe()
        } else {
            process.standardInput = FileHandle.nullDevice
        }

        let stdoutHandle = stdoutPipe.fileHandleForReading
        let stderrHandle = stderrPipe.fileHandleForReading
        let captureQueue = DispatchQueue(label: "cmux.remote.process.capture")
        let exitSemaphore = DispatchSemaphore(value: 0)
        var stdoutData = Data()
        var stderrData = Data()
        let captureGroup = DispatchGroup()
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }
        captureGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = stdoutHandle.readDataToEndOfFile()
            captureQueue.sync {
                stdoutData = data
            }
            captureGroup.leave()
        }
        captureGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = stderrHandle.readDataToEndOfFile()
            captureQueue.sync {
                stderrData = data
            }
            captureGroup.leave()
        }

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            debugLog(
                "remote.proc.launchFailed exec=\(URL(fileURLWithPath: executable).lastPathComponent) " +
                "error=\(error.localizedDescription)"
            )
            throw NSError(domain: "cmux.remote.process", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to launch \(URL(fileURLWithPath: executable).lastPathComponent): \(error.localizedDescription)",
            ])
        }
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        if let stdin, let pipe = process.standardInput as? Pipe {
            // A child can exit before reading stdin. With SIGPIPE off for this
            // fd, the throwing write reports EPIPE instead of ending the app.
            let writer = pipe.fileHandleForWriting
            _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
            try? writer.write(contentsOf: stdin)
            try? writer.close()
        }

        let didExitBeforeTimeout = exitSemaphore.wait(timeout: .now() + max(0, timeout)) == .success
        if !didExitBeforeTimeout, process.isRunning {
            process.terminate()
            let terminatedGracefully = exitSemaphore.wait(timeout: .now() + 2.0) == .success
            if !terminatedGracefully, process.isRunning {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            debugLog(
                "remote.proc.timeout exec=\(URL(fileURLWithPath: executable).lastPathComponent) " +
                "timeout=\(Int(timeout)) args=\(debugShellCommand(executable: executable, arguments: arguments))"
            )
            throw NSError(domain: "cmux.remote.process", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "\(URL(fileURLWithPath: executable).lastPathComponent) timed out after \(Int(timeout))s",
            ])
        }

        _ = captureGroup.wait(timeout: .now() + 2.0)
        try? stdoutHandle.close()
        try? stderrHandle.close()
        let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
        let stderr = String(data: stderrData, encoding: .utf8) ?? ""
        debugLog(
            "remote.proc.end exec=\(URL(fileURLWithPath: executable).lastPathComponent) " +
            "status=\(process.terminationStatus) stdout=\(Self.debugLogSnippet(stdout)) " +
            "stderr=\(Self.debugLogSnippet(stderr))"
        )
        return CommandResult(status: process.terminationStatus, stdout: stdout, stderr: stderr)
    }

    private func bootstrapDaemonLocked() throws -> DaemonHello {
        debugLog("remote.bootstrap.begin \(debugConfigSummary())")
        let version = Self.remoteDaemonVersion()
        let bootstrapState = try probeRemoteBootstrapStateLocked(version: version)
        let platform = bootstrapState.platform
        let remotePath = Self.remoteDaemonPath(version: version, goOS: platform.goOS, goArch: platform.goArch)
        let explicitOverrideBinary = Self.explicitRemoteDaemonBinaryURL()
        let forceExplicitOverrideInstall = explicitOverrideBinary != nil
        debugLog(
            "remote.bootstrap.platform os=\(platform.goOS) arch=\(platform.goArch) " +
            "version=\(version) remotePath=\(remotePath) " +
            "allowLocalBuildFallback=\(Self.allowLocalDaemonBuildFallback() ? 1 : 0) " +
            "explicitOverride=\(forceExplicitOverrideInstall ? 1 : 0)"
        )

        let hadExistingBinary = bootstrapState.binaryExists
        debugLog("remote.bootstrap.binaryExists remotePath=\(remotePath) exists=\(hadExistingBinary ? 1 : 0)")
        if forceExplicitOverrideInstall || !hadExistingBinary {
            let localBinary = try buildLocalDaemonBinary(goOS: platform.goOS, goArch: platform.goArch, version: version)
            try uploadRemoteDaemonBinaryLocked(localBinary: localBinary, remotePath: remotePath)
        }

        var hello: DaemonHello
        do {
            hello = try helloRemoteDaemonLocked(remotePath: remotePath)
        } catch {
            guard hadExistingBinary else {
                throw error
            }
            debugLog(
                "remote.bootstrap.helloRetry remotePath=\(remotePath) " +
                "detail=\(error.localizedDescription)"
            )
            let localBinary = try buildLocalDaemonBinary(goOS: platform.goOS, goArch: platform.goArch, version: version)
            try uploadRemoteDaemonBinaryLocked(localBinary: localBinary, remotePath: remotePath)
            hello = try helloRemoteDaemonLocked(remotePath: remotePath)
        }
        if hadExistingBinary, !hello.capabilities.contains(WorkspaceRemoteDaemonRPCClient.requiredProxyStreamCapability) {
            debugLog("remote.bootstrap.capabilityMissing remotePath=\(remotePath) capabilities=\(hello.capabilities.joined(separator: ","))")
            let localBinary = try buildLocalDaemonBinary(goOS: platform.goOS, goArch: platform.goArch, version: version)
            try uploadRemoteDaemonBinaryLocked(localBinary: localBinary, remotePath: remotePath)
            hello = try helloRemoteDaemonLocked(remotePath: remotePath)
        }

        debugLog(
            "remote.bootstrap.ready name=\(hello.name) version=\(hello.version) " +
            "capabilities=\(hello.capabilities.joined(separator: ",")) remotePath=\(hello.remotePath)"
        )
        if let connectionAttemptStartedAt {
            debugLog(
                "remote.timing.bootstrap.ready elapsedMs=\(Int(Date().timeIntervalSince(connectionAttemptStartedAt) * 1000)) " +
                "\(debugConfigSummary())"
            )
        }
        return hello
    }

    static func remoteRelayMetadataCleanupScript(relayPort: Int) -> String {
        """
        relay_socket='127.0.0.1:\(relayPort)'
        socket_addr_file="$HOME/.cmux/socket_addr"
        if [ -r "$socket_addr_file" ] && [ "$(tr -d '\\r\\n' < "$socket_addr_file")" = "$relay_socket" ]; then
          rm -f "$socket_addr_file"
        fi
        rm -f "$HOME/.cmux/relay/\(relayPort).auth" "$HOME/.cmux/relay/\(relayPort).daemon_path"
        """
    }

    private func probeRemoteBootstrapStateLocked(version: String) throws -> RemoteBootstrapState {
        let script = """
        cmux_uname_os="$(uname -s)"
        cmux_uname_arch="$(uname -m)"
        printf '%s%s\\n' '\(Self.remotePlatformProbeOSMarker)' "$cmux_uname_os"
        printf '%s%s\\n' '\(Self.remotePlatformProbeArchMarker)' "$cmux_uname_arch"
        case "$(printf '%s' "$cmux_uname_os" | tr '[:upper:]' '[:lower:]')" in
          linux|darwin|freebsd) cmux_go_os="$(printf '%s' "$cmux_uname_os" | tr '[:upper:]' '[:lower:]')" ;;
          *) exit 70 ;;
        esac
        case "$(printf '%s' "$cmux_uname_arch" | tr '[:upper:]' '[:lower:]')" in
          x86_64|amd64) cmux_go_arch=amd64 ;;
          aarch64|arm64) cmux_go_arch=arm64 ;;
          armv7l) cmux_go_arch=arm ;;
          *) exit 71 ;;
        esac
        cmux_remote_path="$HOME/.cmux/bin/c11d-remote/\(version)/${cmux_go_os}-${cmux_go_arch}/c11d-remote"
        if [ -x "$cmux_remote_path" ]; then
          printf '%syes\\n' '\(Self.remotePlatformProbeExistsMarker)'
        else
          printf '%sno\\n' '\(Self.remotePlatformProbeExistsMarker)'
        fi
        """
        let command = "sh -c \(Self.shellSingleQuoted(script))"
        let result = try sshExec(arguments: sshCommonArguments(batchMode: true) + [configuration.destination, command], timeout: 20)

        let lines = result.stdout
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let unameOS = lines.first { $0.hasPrefix(Self.remotePlatformProbeOSMarker) }
            .map { String($0.dropFirst(Self.remotePlatformProbeOSMarker.count)) }
        let unameArch = lines.first { $0.hasPrefix(Self.remotePlatformProbeArchMarker) }
            .map { String($0.dropFirst(Self.remotePlatformProbeArchMarker.count)) }
        guard let unameOS, let unameArch else {
            let detail = Self.bestErrorLine(stderr: result.stderr, stdout: result.stdout) ?? "ssh exited \(result.status)"
            throw NSError(domain: "cmux.remote.daemon", code: 11, userInfo: [
                NSLocalizedDescriptionKey: "failed to query remote platform: \(detail)",
            ])
        }

        guard let goOS = Self.mapUnameOS(unameOS),
              let goArch = Self.mapUnameArch(unameArch) else {
            throw NSError(domain: "cmux.remote.daemon", code: 12, userInfo: [
                NSLocalizedDescriptionKey: "unsupported remote platform \(unameOS)/\(unameArch)",
            ])
        }

        let binaryExists = lines.first { $0.hasPrefix(Self.remotePlatformProbeExistsMarker) }
            .map { String($0.dropFirst(Self.remotePlatformProbeExistsMarker.count)) == "yes" }
        if result.status != 0, binaryExists == nil {
            let detail = Self.bestErrorLine(stderr: result.stderr, stdout: result.stdout) ?? "ssh exited \(result.status)"
            throw NSError(domain: "cmux.remote.daemon", code: 13, userInfo: [
                NSLocalizedDescriptionKey: "failed to query remote daemon state: \(detail)",
            ])
        }

        return RemoteBootstrapState(
            platform: RemotePlatform(goOS: goOS, goArch: goArch),
            binaryExists: binaryExists ?? false
        )
    }

    static let remoteDaemonManifestInfoKey = "CMUXRemoteDaemonManifestJSON"

    static func remoteDaemonManifest(from infoDictionary: [String: Any]?) -> WorkspaceRemoteDaemonManifest? {
        guard let rawManifest = infoDictionary?[remoteDaemonManifestInfoKey] as? String else { return nil }
        let trimmed = rawManifest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(WorkspaceRemoteDaemonManifest.self, from: data)
    }

    private static func remoteDaemonManifest() -> WorkspaceRemoteDaemonManifest? {
        remoteDaemonManifest(from: Bundle.main.infoDictionary)
    }

    private static func remoteDaemonCacheRoot(fileManager: FileManager = .default) throws -> URL {
        StateDirectoryMigration.ensureMigrated(fileManager: fileManager)
        let appSupportRoot = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let cacheRoot = appSupportRoot
            .appendingPathComponent(C11Identity.stateDirectoryName, isDirectory: true)
            .appendingPathComponent("remote-daemons", isDirectory: true)
        try fileManager.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        return cacheRoot
    }

    static func remoteDaemonCachedBinaryURL(
        version: String,
        goOS: String,
        goArch: String,
        fileManager: FileManager = .default
    ) throws -> URL {
        try remoteDaemonCacheRoot(fileManager: fileManager)
            .appendingPathComponent(version, isDirectory: true)
            .appendingPathComponent("\(goOS)-\(goArch)", isDirectory: true)
            .appendingPathComponent("c11d-remote", isDirectory: false)
    }

    private static func sha256Hex(forFile url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func allowLocalDaemonBuildFallback(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["C11_REMOTE_DAEMON_ALLOW_LOCAL_BUILD"] == "1"
            || environment["CMUX_REMOTE_DAEMON_ALLOW_LOCAL_BUILD"] == "1"
    }

    private static func explicitRemoteDaemonBinaryURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        guard allowLocalDaemonBuildFallback(environment: environment) else { return nil }
        let value = environment["C11_REMOTE_DAEMON_BINARY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? environment["CMUX_REMOTE_DAEMON_BINARY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let path = value, !path.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL
    }

    private static func versionedRemoteDaemonBuildURL(goOS: String, goArch: String, version: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("c11-remote-daemon-build", isDirectory: true)
            .appendingPathComponent(version, isDirectory: true)
            .appendingPathComponent("\(goOS)-\(goArch)", isDirectory: true)
            .appendingPathComponent("c11d-remote", isDirectory: false)
    }

    private func downloadRemoteDaemonBinaryLocked(entry: WorkspaceRemoteDaemonManifest.Entry, version: String) throws -> URL {
        guard let url = URL(string: entry.downloadURL) else {
            throw NSError(domain: "cmux.remote.daemon", code: 25, userInfo: [
                NSLocalizedDescriptionKey: "remote daemon manifest has an invalid download URL",
            ])
        }

        let cacheURL = try Self.remoteDaemonCachedBinaryURL(version: version, goOS: entry.goOS, goArch: entry.goArch)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let request = NSMutableURLRequest(url: url)
        request.timeoutInterval = 60
        request.setValue("c11/\(version)", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral)

        let semaphore = DispatchSemaphore(value: 0)
        var downloadedURL: URL?
        var downloadError: Error?
        session.downloadTask(with: request as URLRequest) { localURL, response, error in
            defer { semaphore.signal() }
            if let error {
                downloadError = error
                return
            }
            if let httpResponse = response as? HTTPURLResponse,
               !(200...299).contains(httpResponse.statusCode) {
                downloadError = NSError(domain: "cmux.remote.daemon", code: 26, userInfo: [
                    NSLocalizedDescriptionKey: "remote daemon download failed with HTTP \(httpResponse.statusCode)",
                ])
                return
            }
            downloadedURL = localURL
        }.resume()
        _ = semaphore.wait(timeout: .now() + 75.0)
        session.finishTasksAndInvalidate()

        if let downloadError {
            throw downloadError
        }
        guard let downloadedURL else {
            throw NSError(domain: "cmux.remote.daemon", code: 27, userInfo: [
                NSLocalizedDescriptionKey: "remote daemon download did not produce a file",
            ])
        }

        let downloadedSHA = try Self.sha256Hex(forFile: downloadedURL)
        guard downloadedSHA == entry.sha256.lowercased() else {
            throw NSError(domain: "cmux.remote.daemon", code: 28, userInfo: [
                NSLocalizedDescriptionKey: "remote daemon checksum mismatch for \(entry.assetName)",
            ])
        }

        let tempURL = cacheURL.deletingLastPathComponent()
            .appendingPathComponent(".\(cacheURL.lastPathComponent).tmp-\(UUID().uuidString)")
        try? fileManager.removeItem(at: tempURL)
        try fileManager.moveItem(at: downloadedURL, to: tempURL)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempURL.path)
        try? fileManager.removeItem(at: cacheURL)
        try fileManager.moveItem(at: tempURL, to: cacheURL)
        return cacheURL
    }

    private func buildLocalDaemonBinary(goOS: String, goArch: String, version: String) throws -> URL {
        if let explicitBinary = Self.explicitRemoteDaemonBinaryURL(),
           FileManager.default.isExecutableFile(atPath: explicitBinary.path) {
            debugLog("remote.build.explicit path=\(explicitBinary.path)")
            return explicitBinary
        }

        if let manifest = Self.remoteDaemonManifest(),
           manifest.appVersion == version,
           let entry = manifest.entry(goOS: goOS, goArch: goArch) {
            let cacheURL = try Self.remoteDaemonCachedBinaryURL(version: manifest.appVersion, goOS: goOS, goArch: goArch)
            if FileManager.default.fileExists(atPath: cacheURL.path) {
                let cachedSHA = try Self.sha256Hex(forFile: cacheURL)
                if cachedSHA == entry.sha256.lowercased(),
                   FileManager.default.isExecutableFile(atPath: cacheURL.path) {
                    debugLog("remote.build.cached path=\(cacheURL.path)")
                    return cacheURL
                }
                try? FileManager.default.removeItem(at: cacheURL)
            }
            let downloadedURL = try downloadRemoteDaemonBinaryLocked(entry: entry, version: manifest.appVersion)
            debugLog("remote.build.downloaded path=\(downloadedURL.path)")
            return downloadedURL
        }

        guard Self.allowLocalDaemonBuildFallback() else {
            throw NSError(domain: "cmux.remote.daemon", code: 20, userInfo: [
                NSLocalizedDescriptionKey: "this build does not include a verified c11d-remote manifest for \(goOS)-\(goArch). Use a release/nightly build, or set C11_REMOTE_DAEMON_ALLOW_LOCAL_BUILD=1 for a dev-only fallback.",
            ])
        }

        guard let repoRoot = Self.findRepoRoot() else {
            throw NSError(domain: "cmux.remote.daemon", code: 20, userInfo: [
                NSLocalizedDescriptionKey: "cannot locate c11 repo root for dev-only c11d-remote build fallback",
            ])
        }
        let daemonRoot = repoRoot.appendingPathComponent("daemon/remote", isDirectory: true)
        let goModPath = daemonRoot.appendingPathComponent("go.mod").path
        guard FileManager.default.fileExists(atPath: goModPath) else {
            throw NSError(domain: "cmux.remote.daemon", code: 21, userInfo: [
                NSLocalizedDescriptionKey: "missing daemon module at \(goModPath)",
            ])
        }
        guard let goBinary = Self.which("go") else {
            throw NSError(domain: "cmux.remote.daemon", code: 22, userInfo: [
                NSLocalizedDescriptionKey: "go is required for the dev-only c11d-remote build fallback",
            ])
        }

        let output = Self.versionedRemoteDaemonBuildURL(goOS: goOS, goArch: goArch, version: version)
        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)

        var env = ProcessInfo.processInfo.environment
        env["GOOS"] = goOS
        env["GOARCH"] = goArch
        env["CGO_ENABLED"] = "0"
        let ldflags = "-s -w -X main.version=\(version)"
        let result = try runProcess(
            executable: goBinary,
            arguments: ["build", "-trimpath", "-buildvcs=false", "-ldflags", ldflags, "-o", output.path, "./cmd/c11d-remote"],
            environment: env,
            currentDirectory: daemonRoot,
            stdin: nil,
            timeout: 90
        )
        guard result.status == 0 else {
            let detail = Self.bestErrorLine(stderr: result.stderr, stdout: result.stdout) ?? "go build failed with status \(result.status)"
            throw NSError(domain: "cmux.remote.daemon", code: 23, userInfo: [
                NSLocalizedDescriptionKey: "failed to build c11d-remote: \(detail)",
            ])
        }
        guard FileManager.default.isExecutableFile(atPath: output.path) else {
            throw NSError(domain: "cmux.remote.daemon", code: 24, userInfo: [
                NSLocalizedDescriptionKey: "c11d-remote build output is not executable",
            ])
        }
        debugLog("remote.build.output path=\(output.path)")
        return output
    }

    private func uploadRemoteDaemonBinaryLocked(localBinary: URL, remotePath: String) throws {
        let remoteDirectory = (remotePath as NSString).deletingLastPathComponent
        let remoteTempPath = "\(remotePath).tmp-\(UUID().uuidString.prefix(8))"
        debugLog(
            "remote.upload.begin local=\(localBinary.path) remoteTemp=\(remoteTempPath) remote=\(remotePath)"
        )

        let mkdirScript = "mkdir -p \(Self.shellSingleQuoted(remoteDirectory))"
        let mkdirCommand = "sh -c \(Self.shellSingleQuoted(mkdirScript))"
        let mkdirResult = try sshExec(arguments: sshCommonArguments(batchMode: true) + [configuration.destination, mkdirCommand], timeout: 12)
        guard mkdirResult.status == 0 else {
            let detail = Self.bestErrorLine(stderr: mkdirResult.stderr, stdout: mkdirResult.stdout) ?? "ssh exited \(mkdirResult.status)"
            throw NSError(domain: "cmux.remote.daemon", code: 30, userInfo: [
                NSLocalizedDescriptionKey: "failed to create remote daemon directory: \(detail)",
            ])
        }

        let scpSSHOptions = backgroundSSHOptions(configuration.sshOptions)
        var scpArgs: [String] = ["-q"]
        if !hasSSHOptionKey(scpSSHOptions, key: "StrictHostKeyChecking") {
            scpArgs += ["-o", "StrictHostKeyChecking=accept-new"]
        }
        scpArgs += ["-o", "ControlMaster=no"]
        if let port = configuration.port {
            scpArgs += ["-P", String(port)]
        }
        if let identityFile = configuration.identityFile,
           !identityFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            scpArgs += ["-i", identityFile]
        }
        for option in scpSSHOptions {
            scpArgs += ["-o", option]
        }
        scpArgs += [localBinary.path, "\(configuration.destination):\(remoteTempPath)"]
        let scpResult = try scpExec(arguments: scpArgs, timeout: 45)
        guard scpResult.status == 0 else {
            let detail = Self.bestErrorLine(stderr: scpResult.stderr, stdout: scpResult.stdout) ?? "scp exited \(scpResult.status)"
            throw NSError(domain: "cmux.remote.daemon", code: 31, userInfo: [
                NSLocalizedDescriptionKey: "failed to upload c11d-remote: \(detail)",
            ])
        }

        let finalizeScript = """
        chmod 755 \(Self.shellSingleQuoted(remoteTempPath)) && \
        mv \(Self.shellSingleQuoted(remoteTempPath)) \(Self.shellSingleQuoted(remotePath))
        """
        let finalizeCommand = "sh -c \(Self.shellSingleQuoted(finalizeScript))"
        let finalizeResult = try sshExec(arguments: sshCommonArguments(batchMode: true) + [configuration.destination, finalizeCommand], timeout: 12)
        guard finalizeResult.status == 0 else {
            let detail = Self.bestErrorLine(stderr: finalizeResult.stderr, stdout: finalizeResult.stdout) ?? "ssh exited \(finalizeResult.status)"
            throw NSError(domain: "cmux.remote.daemon", code: 32, userInfo: [
                NSLocalizedDescriptionKey: "failed to install remote daemon binary: \(detail)",
            ])
        }
    }

    private func helloRemoteDaemonLocked(remotePath: String) throws -> DaemonHello {
        let request = #"{"id":1,"method":"hello","params":{}}"#
        let script = "printf '%s\\n' \(Self.shellSingleQuoted(request)) | \(Self.shellSingleQuoted(remotePath)) serve --stdio"
        let command = "sh -c \(Self.shellSingleQuoted(script))"
        let result = try sshExec(arguments: sshCommonArguments(batchMode: true) + [configuration.destination, command], timeout: 12)
        guard result.status == 0 else {
            let detail = Self.bestErrorLine(stderr: result.stderr, stdout: result.stdout) ?? "ssh exited \(result.status)"
            throw NSError(domain: "cmux.remote.daemon", code: 40, userInfo: [
                NSLocalizedDescriptionKey: "failed to start remote daemon: \(detail)",
            ])
        }

        let responseLine = result.stdout
            .split(separator: "\n")
            .map(String.init)
            .first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? ""
        guard !responseLine.isEmpty,
              let data = responseLine.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] else {
            throw NSError(domain: "cmux.remote.daemon", code: 41, userInfo: [
                NSLocalizedDescriptionKey: "remote daemon hello returned invalid JSON",
            ])
        }

        if let ok = payload["ok"] as? Bool, !ok {
            let errorMessage: String = {
                if let errorObject = payload["error"] as? [String: Any],
                   let message = errorObject["message"] as? String,
                   !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return message
                }
                return "hello call failed"
            }()
            throw NSError(domain: "cmux.remote.daemon", code: 42, userInfo: [
                NSLocalizedDescriptionKey: "remote daemon hello failed: \(errorMessage)",
            ])
        }

        let resultObject = payload["result"] as? [String: Any] ?? [:]
        let name = (resultObject["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (resultObject["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let capabilities = (resultObject["capabilities"] as? [String]) ?? []
        return DaemonHello(
            name: (name?.isEmpty == false ? name! : "c11d-remote"),
            version: (version?.isEmpty == false ? version! : "dev"),
            capabilities: capabilities,
            remotePath: remotePath
        )
    }

    private func debugLog(_ message: @autoclosure () -> String) {
#if DEBUG
        dlog(message())
#endif
    }

    private func debugConfigSummary() -> String {
        let controlPath = Self.debugSSHOptionValue(named: "ControlPath", in: configuration.sshOptions) ?? "nil"
        return
            "target=\(configuration.displayTarget) port=\(configuration.port.map(String.init) ?? "nil") " +
            "relayPort=\(configuration.relayPort.map(String.init) ?? "nil") " +
            "localSocket=\(configuration.localSocketPath ?? "nil") " +
            "controlPath=\(controlPath)"
    }

    private func debugShellCommand(executable: String, arguments: [String]) -> String {
        ([URL(fileURLWithPath: executable).lastPathComponent] + arguments)
            .map(Self.shellSingleQuoted)
            .joined(separator: " ")
    }

    private static func debugSSHOptionValue(named key: String, in options: [String]) -> String? {
        let loweredKey = key.lowercased()
        for option in options {
            let trimmed = option.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2,
               parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == loweredKey {
                return parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    private static func debugLogSnippet(_ text: String, limit: Int = 160) -> String {
        let normalized = text
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "\"\"" }
        if normalized.count <= limit {
            return normalized
        }
        return String(normalized.prefix(limit)) + "..."
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    static func remoteCLIWrapperScript() -> String {
        """
        #!/bin/sh
        echo 'c11 commands are not available over c11 ssh in this version' >&2
        exit 1
        """
    }

    private static func mapUnameOS(_ raw: String) -> String? {
        switch raw.lowercased() {
        case "linux":
            return "linux"
        case "darwin":
            return "darwin"
        case "freebsd":
            return "freebsd"
        default:
            return nil
        }
    }

    private static func mapUnameArch(_ raw: String) -> String? {
        switch raw.lowercased() {
        case "x86_64", "amd64":
            return "amd64"
        case "aarch64", "arm64":
            return "arm64"
        case "armv7l":
            return "arm"
        default:
            return nil
        }
    }

    private static func remoteDaemonVersion() -> String {
        let bundleVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseVersion = (bundleVersion?.isEmpty == false) ? bundleVersion! : "dev"
        guard allowLocalDaemonBuildFallback(),
              let sourceFingerprint = remoteDaemonSourceFingerprint(),
              !sourceFingerprint.isEmpty else {
            return baseVersion
        }
        return "\(baseVersion)-dev-\(sourceFingerprint)"
    }

    private static let cachedRemoteDaemonSourceFingerprint: String? = computeRemoteDaemonSourceFingerprint()

    private static func remoteDaemonSourceFingerprint() -> String? {
        cachedRemoteDaemonSourceFingerprint
    }

    private static func computeRemoteDaemonSourceFingerprint(fileManager: FileManager = .default) -> String? {
        guard let repoRoot = findRepoRoot() else { return nil }
        let daemonRoot = repoRoot.appendingPathComponent("daemon/remote", isDirectory: true)
        guard let enumerator = fileManager.enumerator(
            at: daemonRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var relativePaths: [String] = []
        for case let fileURL as URL in enumerator {
            guard let resourceValues = try? fileURL.resourceValues(forKeys: [.isRegularFileKey]),
                  resourceValues.isRegularFile == true else {
                continue
            }

            let relativePath = fileURL.path.replacingOccurrences(of: daemonRoot.path + "/", with: "")
            if relativePath == "go.mod" || relativePath == "go.sum" || relativePath.hasSuffix(".go") {
                relativePaths.append(relativePath)
            }
        }

        guard !relativePaths.isEmpty else { return nil }

        let digest = SHA256.hash(data: relativePaths.sorted().reduce(into: Data()) { partialResult, relativePath in
            let fileURL = daemonRoot.appendingPathComponent(relativePath, isDirectory: false)
            guard let fileData = try? Data(contentsOf: fileURL) else { return }
            partialResult.append(Data(relativePath.utf8))
            partialResult.append(0)
            partialResult.append(fileData)
            partialResult.append(0)
        })
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(12))
    }

    private static func remoteDaemonPath(version: String, goOS: String, goArch: String) -> String {
        ".cmux/bin/c11d-remote/\(version)/\(goOS)-\(goArch)/c11d-remote"
    }

    private static func which(_ executable: String) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for component in path.split(separator: ":") {
            let candidate = String(component) + "/" + executable
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func findRepoRoot() -> URL? {
        var candidates: [URL] = []
        #if DEBUG
        // The checkout this build came from. Debug only: in a release, #filePath
        // would ship the builder's home path in the binary (C11H-133).
        let compileTimeRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // repo root
        candidates.append(compileTimeRoot)
        #endif
        let environment = ProcessInfo.processInfo.environment
        if let envRoot = c11Env("C11_REMOTE_DAEMON_SOURCE_ROOT", in: environment),
           !envRoot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidates.append(URL(fileURLWithPath: envRoot, isDirectory: true))
        }
        // `CMUXTERM_REPO_ROOT` predates the `CMUX_`/`C11_` twin scheme (note the
        // `CMUXTERM_` prefix), so its canonical twin is read explicitly here.
        if let envRoot = environment["C11_REPO_ROOT"] ?? environment["CMUXTERM_REPO_ROOT"],
           !envRoot.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidates.append(URL(fileURLWithPath: envRoot, isDirectory: true))
        }
        candidates.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true))
        if let executable = Bundle.main.executableURL?.deletingLastPathComponent() {
            candidates.append(executable)
            candidates.append(executable.deletingLastPathComponent())
            candidates.append(executable.deletingLastPathComponent().deletingLastPathComponent())
        }

        let fm = FileManager.default
        for base in candidates {
            var cursor = base.standardizedFileURL
            for _ in 0..<10 {
                let marker = cursor.appendingPathComponent("daemon/remote/go.mod").path
                if fm.fileExists(atPath: marker) {
                    return cursor
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path {
                    break
                }
                cursor = parent
            }
        }
        return nil
    }

    private static func bestErrorLine(stderr: String, stdout: String = "") -> String? {
        if let stderrLine = meaningfulErrorLine(in: stderr) {
            return stderrLine
        }
        if let stdoutLine = meaningfulErrorLine(in: stdout) {
            return stdoutLine
        }
        return nil
    }

    private static func meaningfulErrorLine(in text: String) -> String? {
        let lines = text
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for line in lines.reversed() where !isNoiseLine(line) {
            return line
        }
        return lines.last
    }

    private static func isNoiseLine(_ line: String) -> Bool {
        let lowered = line.lowercased()
        if lowered.hasPrefix("warning: permanently added") { return true }
        if lowered.hasPrefix("debug") { return true }
        if lowered.hasPrefix("transferred:") { return true }
        if lowered.hasPrefix("openbsd_") { return true }
        if lowered.contains("pseudo-terminal will not be allocated") { return true }
        return false
    }

    private static func retrySuffix(retry: Int, delay: TimeInterval) -> String {
        let seconds = max(1, Int(delay.rounded()))
        return " (retry \(retry) in \(seconds)s)"
    }

    private static func shouldEscalateProxyErrorToBootstrap(_ detail: String) -> Bool {
        let lowered = detail.lowercased()
        return lowered.contains("remote daemon transport failed")
            || lowered.contains("daemon transport closed stdout")
            || lowered.contains("daemon transport exited")
            || lowered.contains("daemon transport is not connected")
            || lowered.contains("daemon transport stopped")
    }

}

enum SidebarLogLevel: String {
    case info
    case progress
    case success
    case warning
    case error
}

struct SidebarLogEntry {
    let message: String
    let level: SidebarLogLevel
    let source: String?
    let timestamp: Date
}

struct SidebarProgressState {
    let value: Double
    let label: String?
    /// TEL-2: wall-clock stamp of when this progress value was written. Defaulted
    /// to `Date()` so the synthesized memberwise initializer keeps every existing
    /// `SidebarProgressState(value:label:)` call site compiling while stamping each
    /// fresh write "now".
    var timestamp: Date = Date()
}

struct SidebarGitBranchState {
    let branch: String
    let isDirty: Bool
}

enum WorkspaceRemoteConnectionState: String {
    case disconnected
    case connecting
    case connected
    case error
}

enum WorkspaceRemoteDaemonState: String {
    case unavailable
    case bootstrapping
    case ready
    case error
}

struct WorkspaceRemoteDaemonStatus: Equatable {
    var state: WorkspaceRemoteDaemonState = .unavailable
    var detail: String?
    var version: String?
    var name: String?
    var capabilities: [String] = []
    var remotePath: String?

    func payload() -> [String: Any] {
        [
            "state": state.rawValue,
            "detail": detail ?? NSNull(),
            "version": version ?? NSNull(),
            "name": name ?? NSNull(),
            "capabilities": capabilities,
            "remote_path": remotePath ?? NSNull(),
        ]
    }
}

struct WorkspaceRemoteConfiguration: Equatable {
    let destination: String
    let port: Int?
    let identityFile: String?
    let sshOptions: [String]
    let localProxyPort: Int?
    let relayPort: Int?
    let relayID: String?
    let relayToken: String?
    let localSocketPath: String?
    let terminalStartupCommand: String?

    var displayTarget: String {
        guard let port else { return destination }
        return "\(destination):\(port)"
    }

    var proxyBrokerTransportKey: String {
        let normalizedDestination = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPort = port.map(String.init) ?? ""
        let normalizedIdentity = identityFile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalizedLocalProxyPort = localProxyPort.map(String.init) ?? ""
        let normalizedOptions = Self.proxyBrokerSSHOptions(sshOptions).joined(separator: "\u{1f}")
        return [normalizedDestination, normalizedPort, normalizedIdentity, normalizedOptions, normalizedLocalProxyPort]
            .joined(separator: "\u{1e}")
    }

    private static func proxyBrokerSSHOptions(_ options: [String]) -> [String] {
        options.compactMap { option in
            let trimmed = option.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return trimmed
        }.filter { option in
            proxyBrokerSSHOptionKey(option) != "controlpath"
        }
    }

    private static func proxyBrokerSSHOptionKey(_ option: String) -> String? {
        let trimmed = option.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed
            .split(whereSeparator: { $0 == "=" || $0.isWhitespace })
            .first
            .map(String.init)?
            .lowercased()
    }
}

enum SidebarPullRequestStatus: String {
    case open
    case merged
    case closed
}

enum SidebarPullRequestChecksStatus: String {
    case pass
    case fail
    case pending
}

private func normalizedSidebarBranchName(_ branch: String?) -> String? {
    guard let branch else { return nil }
    let trimmed = branch.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

struct SidebarPullRequestState: Equatable {
    let number: Int
    let label: String
    let url: URL
    let status: SidebarPullRequestStatus
    let branch: String?
    let checks: SidebarPullRequestChecksStatus?

    init(
        number: Int,
        label: String,
        url: URL,
        status: SidebarPullRequestStatus,
        branch: String? = nil,
        checks: SidebarPullRequestChecksStatus? = nil
    ) {
        self.number = number
        self.label = label
        self.url = url
        self.status = status
        self.branch = normalizedSidebarBranchName(branch)
        self.checks = checks
    }
}

enum SidebarBranchOrdering {
    struct BranchEntry: Equatable {
        let name: String
        let isDirty: Bool
    }

    // (C11-106) `struct BranchDirectoryEntry` and
    // `static func orderedUniqueBranchDirectoryEntries(...)` were
    // retired alongside `sidebarBranchDirectoryEntriesInDisplayOrder`
    // — they fed the legacy AC24-retired text branch+directory row.
    // The worktree+branch chips that replaced that row consume
    // `WorktreeChipRow` directly via `WorktreeChipProjector`. Grep
    // confirms no other consumer; both `c11-logic` and `c11-unit`
    // compile after removal.

    static func orderedPaneIds(tree: ExternalTreeNode) -> [String] {
        switch tree {
        case .pane(let pane):
            return [pane.id]
        case .split(let split):
            // Bonsplit split order matches visual order for both horizontal and vertical splits.
            return orderedPaneIds(tree: split.first) + orderedPaneIds(tree: split.second)
        }
    }

    static func orderedPanelIds(
        tree: ExternalTreeNode,
        panePanels: [String: [UUID]],
        fallbackPanelIds: [UUID]
    ) -> [UUID] {
        var ordered: [UUID] = []
        var seen: Set<UUID> = []

        for paneId in orderedPaneIds(tree: tree) {
            for panelId in panePanels[paneId] ?? [] {
                if seen.insert(panelId).inserted {
                    ordered.append(panelId)
                }
            }
        }

        for panelId in fallbackPanelIds {
            if seen.insert(panelId).inserted {
                ordered.append(panelId)
            }
        }

        return ordered
    }

    static func orderedUniqueBranches(
        orderedPanelIds: [UUID],
        panelBranches: [UUID: SidebarGitBranchState],
        fallbackBranch: SidebarGitBranchState?
    ) -> [BranchEntry] {
        var orderedNames: [String] = []
        var branchDirty: [String: Bool] = [:]

        for panelId in orderedPanelIds {
            guard let state = panelBranches[panelId] else { continue }
            let name = state.branch.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }

            if branchDirty[name] == nil {
                orderedNames.append(name)
                branchDirty[name] = state.isDirty
            } else if state.isDirty {
                branchDirty[name] = true
            }
        }

        if orderedNames.isEmpty, let fallbackBranch {
            let name = fallbackBranch.branch.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return [BranchEntry(name: name, isDirty: fallbackBranch.isDirty)]
            }
        }

        return orderedNames.map { name in
            BranchEntry(name: name, isDirty: branchDirty[name] ?? false)
        }
    }

    static func orderedUniquePullRequests(
        orderedPanelIds: [UUID],
        panelPullRequests: [UUID: SidebarPullRequestState],
        fallbackPullRequest: SidebarPullRequestState?
    ) -> [SidebarPullRequestState] {
        func statusPriority(_ status: SidebarPullRequestStatus) -> Int {
            switch status {
            case .merged: return 3
            case .open: return 2
            case .closed: return 1
            }
        }

        func checksPriority(_ checks: SidebarPullRequestChecksStatus?) -> Int {
            switch checks {
            case .fail: return 3
            case .pending: return 2
            case .pass: return 1
            case nil: return 0
            }
        }

        func normalizedReviewURLKey(for url: URL) -> String {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                return url.absoluteString
            }

            // Treat URL variants that differ only by query/fragment as the same review item.
            components.query = nil
            components.fragment = nil
            let scheme = components.scheme?.lowercased() ?? ""
            let host = components.host?.lowercased() ?? ""
            let port = components.port.map { ":\($0)" } ?? ""
            var path = components.path
            if path.hasSuffix("/"), path.count > 1 {
                path.removeLast()
            }
            return "\(scheme)://\(host)\(port)\(path)"
        }

        func reviewKey(for state: SidebarPullRequestState) -> String {
            "\(state.label.lowercased())#\(state.number)|\(normalizedReviewURLKey(for: state.url))"
        }

        var orderedKeys: [String] = []
        var pullRequestsByKey: [String: SidebarPullRequestState] = [:]

        for panelId in orderedPanelIds {
            guard let state = panelPullRequests[panelId] else { continue }
            let key = reviewKey(for: state)
            if pullRequestsByKey[key] == nil {
                orderedKeys.append(key)
                pullRequestsByKey[key] = state
                continue
            }
            guard let existing = pullRequestsByKey[key] else { continue }
            if statusPriority(state.status) > statusPriority(existing.status) {
                pullRequestsByKey[key] = state
            } else if state.status == existing.status,
                      checksPriority(state.checks) > checksPriority(existing.checks) {
                pullRequestsByKey[key] = state
            }
        }

        if orderedKeys.isEmpty, let fallbackPullRequest {
            return [fallbackPullRequest]
        }

        return orderedKeys.compactMap { pullRequestsByKey[$0] }
    }
}

struct ClosedBrowserPanelRestoreSnapshot {
    let workspaceId: UUID
    let url: URL?
    let profileID: UUID?
    let originalPaneId: UUID
    let originalPanelIndex: Int
    let fallbackSplitOrientation: SplitOrientation?
    let fallbackSplitInsertFirst: Bool
    let fallbackAnchorPaneId: UUID?
}

/// C11-134: per-type surface counts carried by `surface.shape` breadcrumbs.
struct PanelShapeCounts: Equatable {
    var terminals = 0
    var browsers = 0
    var markdown = 0
}

/// Workspace represents a sidebar tab.
/// Each workspace contains one BonsplitController that manages split panes and nested surfaces.
@MainActor
final class Workspace: Identifiable, ObservableObject {
    let id: UUID
    /// The N of this workspace's `workspace:N` ref, shown on its sidebar card
    /// as "WS N". Same number the CLI resolves; like every short ref it lasts
    /// for the current c11 process only.
    private(set) lazy var displayOrdinal: Int =
        TerminalController.shared.workspaceOrdinal(forWorkspaceUUID: id)
    /// The active theme's `[states]`, refreshed with the bonsplit chrome. Not
    /// published: a change re-syncs the tab marks, which publish themselves.
    private(set) var themeStatePalette = ThemeStatePalette.unset
    /// c11 (C11H-197): the theme override of the window this workspace was last
    /// shown in (nil follows the app theme). `WorkspaceContentView` sets it on
    /// appear and on change; `applyGhosttyChrome` paints the bonsplit chrome with it.
    var windowThemeName: String?
    @Published var title: String
    @Published var customTitle: String? {
        // C11H-101: a workspace rename reaches disk without waiting for the tick.
        didSet { if oldValue != customTitle { AppDelegate.shared?.noteLayoutChanged(source: "workspace.rename") } }
    }
    @Published var isPinned: Bool = false
    /// Joining or leaving a group can change which Captain this workspace
    /// resolves (its own key first, then its group's).
    @Published var groupId: UUID? = nil {
        didSet { if oldValue != groupId { WorkspaceCaptainCoordinator.shared.invalidate() } }
    }
    @Published var customColor: String?  // hex string, e.g. "#C0392B"
    @Published var currentDirectory: String
    /// C11H-363: true while `currentDirectory` was last copied from a
    /// terminal on another machine. That path names a file there (one that
    /// may also exist here), so it is never offered as a folder on this Mac.
    @Published private(set) var currentDirectoryIsRemoteReport = false
    /// Stable project-level cwd. Every new terminal surface in the workspace
    /// starts here (see `newSurfaceWorkingDirectory`). Unlike
    /// `currentDirectory`, this does not follow shell navigation.
    @Published private(set) var rootDirectory: String? {
        didSet { if oldValue != rootDirectory { refreshMissionObservation() } }
    }
    @Published private(set) var mission: WorkspaceMission?
    private lazy var missionBinding = WorkspaceMissionBinding(receiveDocument: { [weak self] document in
        guard let self else { return }
        if self.mission != document?.mission { self.mission = document?.mission }
        WorkspaceMetadataStore.shared.setCaptainDefault(workspaceId: self.id,
            address: document?.captain, path: document?.path)
    })
    var missionRoot: String? { remoteConfiguration == nil ? rootDirectory : nil }
    /// C11-238: armed while the workspace has no root, so the first cwd its
    /// focused shell reports (other than home or `/`) becomes the root. Any
    /// root assignment or clear disarms it, so auto-adoption never overrides
    /// the operator.
    private(set) var rootAdoptionArmed: Bool = false

    /// Publishes the new `customColor` value whenever it changes via `setCustomColor`.
    /// Used by `WorkspaceContentView` to re-apply bonsplit chrome (divider color, frame
    /// tint) without waiting for a full SwiftUI render pass. The plumbed `applyGhosttyChrome`
    /// already runs a no-op guard, so rapid changes are safe.
    let customColorDidChange = PassthroughSubject<String?, Never>()

    /// KVO observer on `UserDefaults.standard.chromeScalePreset`. Keeps the
    /// Bonsplit configuration in sync with the persisted App Chrome UI Scale
    /// preset for any writer (Settings UI, `defaults write`, future migrations).
    /// Workspace itself is `@MainActor final class : ObservableObject`, not an
    /// NSObject subclass, so KVO has to live on this composed helper. (C11-6)
    private var chromeScaleObserver: ChromeScaleObserver?

    /// Keeps the Bonsplit Browser / Markdown spawn buttons in sync with the
    /// persisted surface-availability toggles for any writer (Settings UI,
    /// `defaults write`). Same composed-NSObject KVO pattern as
    /// `chromeScaleObserver`.
    private var panelAvailabilityObserver: PanelAvailabilityObserver?

    /// Keeps the Bonsplit "N: " tab-ordinal prefix in sync with the persisted
    /// "Show surface IDs in tab titles" toggle for any writer (Settings UI,
    /// `defaults write`). Same composed-NSObject KVO pattern as
    /// `chromeScaleObserver`.
    private var panelOrdinalDisplayObserver: PanelOrdinalDisplayObserver?
    private var panelLayoutObserver: PanelLayoutObserver?

    /// Read-only string projection for existing UI consumers. The workspace
    /// store owns JSON values, sources, persistence and the file fallback.
    @Published private(set) var metadata: [String: String] = [:]
    @Published var captainSummary: WorkspaceCaptainSummary = .unset
    @Published var captainPanelIDs: Set<UUID> = []
    private var workspaceMetadataObserver: AnyCancellable?
    private(set) var preferredBrowserProfileID: UUID?

    /// The bonsplit controller managing the split panes for this workspace
    let bonsplitController: BonsplitController

    /// Mapping from bonsplit TabID to our Panel instances
    @Published private(set) var panels: [UUID: any Panel] = [:] {
        didSet {
            // C11H-101: create, close and move change the key set. Deferred-start
            // panels are in `panels` before their terminal starts, so they count.
            if oldValue.count != panels.count || !oldValue.keys.allSatisfy({ panels[$0] != nil }) {
                AppDelegate.shared?.noteLayoutChanged(source: "panels")
                WorkspaceCaptainCoordinator.shared.invalidate()
            }
            for panelID in panels.keys where oldValue[panelID] == nil {
                JournalCoordinator.shared.register(panelID: panelID, workspaceID: id)
            }
            for panelID in oldValue.keys where panels[panelID] == nil {
                // A tab move may already have installed its new workspace target,
                // and a moving tab keeps this one until it attaches (C11-490).
                if !movingPanelIds.contains(panelID), JournalCoordinator.shared.target(panelID: panelID) == id {
                    JournalCoordinator.shared.remove(panelID: panelID)
                }
                journalByPanel.removeValue(forKey: panelID)
            }
        }
    }
    private(set) var journalByPanel: [UUID: JournalSnapshot] = [:]
    /// Panels leaving `panels` to attach elsewhere: not a close (C11-490).
    private var movingPanelIds: Set<UUID> = []

    func setJournalSnapshot(_ value: JournalSnapshot?, forPanel panelID: UUID) {
        guard panels[panelID] != nil else { return }
        let prior = journalByPanel[panelID]
        journalByPanel[panelID] = value
        syncSurfacePanelActivityStateForPanel(panelID)
        // C11H-238: every structural event projects a new snapshot (its
        // observation time alone changes), about 1.4 a second under a working
        // fleet. Views read only the presentation fields, so only a change
        // there republishes the workspace and re-renders its row and panes.
        guard prior?.presentation != value?.presentation else { return }
        GraphChurnMeter.note(.journalSnapshot)
        objectWillChange.send()
    }

    /// C11-163 events stream: single create/close chokepoint. Subscribing to
    /// `$panels` and diffing keys catches every surface lifecycle transition
    /// through one path — split, tab, restore, reattach, rollback, bulk
    /// teardown, detach — so no emit site can be missed (amendments C, D). A
    /// `@Published` property can't carry a `didSet` observer, hence the Combine
    /// subscription. `lastKnownPanelIds` is the diff baseline.
    private var panelEventsCancellable: AnyCancellable?
    private var lastKnownPanelIds: Set<UUID> = []
    private var workspaceCreationPendingRestore = false

    /// One current request, observed by the row itself. A parent snapshot is
    /// only an equality input; it must not be the row's delivery mechanism.
    @Published private(set) var sidebarFlashRequest: FocusFlashRequest?

    /// CMUX-10: state for in-flight persistent flashes (one entry per panel).
    /// The Timer is process-local; the manifest is not abused for per-frame
    /// state (per Plan note: write `flash_state=persistent` once on start,
    /// clear once on cancel). Operator/agent visibility comes from the
    /// metadata key, not from persistent timers.
    struct PersistentFlashState {
        let appearance: FlashAppearance
        let timer: Timer
        let startedAt: Date
        var lastBreadcrumbAt: Date?
    }

    @Published private(set) var persistentFlashPanels: [UUID: PersistentFlashState] = [:]

    /// C11-25: workspace-level operator hibernate flag. True when the
    /// operator has explicitly hibernated this workspace via the
    /// "Hibernate Workspace" context menu (or socket equivalent). Survives
    /// `c11 snapshot` / `restore` via the canonical `lifecycle_state`
    /// metadata mirror on each panel — the workspace flag is rebuilt on
    /// restore from "any panel hibernated".
    @Published var isHibernated: Bool = false

    /// Subscriptions for panel updates (e.g., browser title changes)
    private var panelSubscriptions: [UUID: AnyCancellable] = [:]

    /// C11-13 Stage 2: per-workspace mailbox dispatcher. Lazily started by
    /// `startMailboxDispatcher()` (TabManager calls this after wiring a new
    /// workspace into the tab strip); stopped on deinit.
    private var mailboxDispatcher: MailboxDispatcher?

    /// When true, suppresses auto-creation in didSplitPane (programmatic splits handle their own panels)
    private var isProgrammaticSplit = false
    /// C11H-391: the panel c11 is moving into a split (`splitPane(movingTab:)`),
    /// so `shouldSplitPane` knows the split moves that panel and creates
    /// nothing, unless the move empties the area it splits.
    private var splitMoveTab: TabID?
    private var isApplyingSessionSnapshot = false
    private var debugStressPreloadSelectionDepth = 0

    /// Last terminal panel used as an inheritance source (typically last focused terminal).
    private var lastTerminalConfigInheritancePanelId: UUID?
    /// Last known terminal font points from inheritance sources. Used as fallback when
    /// no live terminal surface is currently available.
    private var lastTerminalConfigInheritanceFontPoints: Float?
    /// Per-panel inherited zoom lineage. Descendants reuse this root value unless
    /// a panel is explicitly re-zoomed by the user.
    private var terminalInheritanceFontPointsByPanelId: [UUID: Float] = [:]

    /// Callback used by TabManager to capture recently closed browser panels for Cmd+Shift+T restore.
    var onClosedBrowserPanel: ((ClosedBrowserPanelRestoreSnapshot) -> Void)?
    weak var owningWorkspaceManager: WorkspaceManager?
    private(set) var isRetiredForWindowClose = false

    func retireForWindowClose() {
        isRetiredForWindowClose = true
    }

    /// Workspace-scoped presenter for pane-anchored interactions (close-confirm,
    /// rename, custom-color, socket-triggered agent consent). Per-panel FIFO
    /// queue + soft cap lives inside the runtime. Views observe `.active`.
    let paneInteractionRuntime = AreaInteractionRuntime()

    /// Pane-scoped (rather than panel-scoped) presenter. Shares the same runtime
    /// implementation, but its overlays mount over the entire pane — tab strip
    /// included — so a pane-close confirmation visibly spans every tab it's
    /// about to remove. Keyed by `PaneID.id` (the runtime's `panelId` argument
    /// is just an opaque UUID; using a separate instance keeps panel teardown
    /// from clearing pane-scoped state and vice versa).
    let areaCloseInteractionRuntime = AreaInteractionRuntime()

    /// Mounts pane-scoped overlays as AppKit subviews of the workspace window's
    /// themeFrame so they render above the `WindowTerminalPortal` host (and
    /// thus above terminal/browser portal content). Driven by anchor frames
    /// pushed in from `PaneInteractionOverlayHostView` per pane.
    lazy var areaCloseOverlayController: AreaCloseOverlayController = {
        let controller = AreaCloseOverlayController(
            runtime: areaCloseInteractionRuntime,
            workspaceId: id
        )
        controller.ownerWindow = { [weak self] in
            CloseOverlayFallback.ownerState(of: self?.owningWorkspaceManager?.window)
        }
        return controller
    }()

    /// Workspace-scoped close-confirmation runtime. Distinct keyspace from
    /// `paneInteractionRuntime` (panel-keyed) and `paneCloseInteractionRuntime`
    /// (pane-keyed) so the workspace overlay's lifecycle never collides with
    /// pane-scoped interactions. Only `.confirm` is supported here.
    let workspaceCloseInteractionRuntime = WorkspaceCloseInteractionRuntime()

    /// Mounts the workspace-scoped close-confirmation overlay (a near-black
    /// scrim covering the workspace content area only) as an AppKit subview
    /// of the window's themeFrame, above all portal-hosted content. Anchor
    /// frame pushed in from `WorkspaceCloseOverlayHostView` rendered inside
    /// `WorkspaceContentView` so the cover excludes the sidebar by
    /// construction.
    lazy var workspaceCloseOverlayController: WorkspaceCloseOverlayController = {
        let controller = WorkspaceCloseOverlayController(
            runtime: workspaceCloseInteractionRuntime,
            workspaceId: id
        )
        controller.ownerWindow = { [weak self] in
            CloseOverlayFallback.ownerState(of: self?.owningWorkspaceManager?.window)
        }
        return controller
    }()


    // Closing tabs mutates split layout immediately; terminal views handle their own AppKit
    // layout/size synchronization.

    /// The currently focused pane's panel ID
    var focusedPanelId: UUID? {
        // C11H-238: read only the pane's selection. Reading the selected tab
        // reads every tab in the pane, so the root view, which asks for the
        // focused panel, re-rendered on each activity-mark or title change.
        guard let paneId = bonsplitController.focusedPaneId,
              let bonsplitTabId = bonsplitController.selectedTabId(inPane: paneId) else {
            return nil
        }
        return tabIdFromBonsplitTabId(bonsplitTabId)
    }

    /// The currently focused terminal panel (if any)
    var focusedTerminalPanel: TerminalPanel? {
        guard let panelId = focusedPanelId,
              let panel = panels[panelId] as? TerminalPanel else {
            return nil
        }
        return panel
    }

    func effectiveSelectedPanelId(inPane paneId: PaneID) -> UUID? {
        bonsplitController.selectedTab(inPane: paneId).flatMap { tabIdFromBonsplitTabId($0.id) }
    }

    enum FocusPanelTrigger {
        case standard
        case terminalFirstResponder
    }

    /// Published directory for each panel
    @Published var panelDirectories: [UUID: String] = [:]
    @Published var panelTitles: [UUID: String] = [:] {
        didSet {
            if oldValue != panelTitles {
                AppDelegate.shared?.noteLayoutChanged(source: "panel.title")
                WorkspaceCaptainCoordinator.shared.invalidateTitle()
            }
        }
    }
    @Published private(set) var panelCustomTitles: [UUID: String] = [:] {
        didSet {
            if oldValue != panelCustomTitles {
                AppDelegate.shared?.noteLayoutChanged(source: "panel.rename")
                WorkspaceCaptainCoordinator.shared.invalidateTitle()
            }
        }
    }
    /// Per-surface custom color, normalized as `#RRGGBB`. Identity marker for
    /// individual pane tabs; distinct from workspace-level `customColor` which
    /// drives sidebar/theme chrome. See ticket C11-10.
    @Published private(set) var panelCustomColors: [UUID: String] = [:]
    /// M7 per-surface title-bar collapse state (in-memory, session-scoped).
    @Published var titleBarCollapsed: [UUID: Bool] = [:]
    /// M7 per-surface flag: user explicitly collapsed this surface (suppresses auto-expand).
    @Published var titleBarUserCollapsed: Set<UUID> = []
    /// M7 workspace-scoped visibility for surface title bars (default: visible).
    @Published var titleBarVisible: Bool = true
    /// Terminal session chips keyed by panel. Published so the title bar refreshes.
    /// 2C (C11H-22) is the caller; this store does not observe hc.
    @Published private(set) var sessionPlacements: [UUID: SessionPlacement] = [:]
    private var hcRemoteStatusBindings: [UUID: HCRemoteStatusBinding] = [:]
    /// Ticket 12: each remote panel's lifecycle subscription that binds
    /// `observeHCRemoteStatus` once its exact hc key is known.
    private var hcRemoteStatusFollowers: [UUID: AnyCancellable] = [:]
    private(set) var hcRemoteForeground: [UUID: HCForeground] = [:]
    /// C11H-87: the doorbell's owner for a terminal on another machine, from
    /// that machine's core (`HCRemoteMailboxForeground`), and its last status.
    private(set) var hcRemoteAgentOwnsTerminal: [UUID: Bool] = [:]
    /// C11H-184: since when a remote terminal's link has been reconnecting.
    private var hcRemoteMailboxReconnecting: [UUID: Date] = [:]
    /// C11H-184: since when hc has reported an agent c11 has not confirmed.
    private var hcLocalOwnershipPendingSince: [UUID: Date] = [:]
    /// C11H-184: inline mail a surviving bridge holds, and carried claims
    /// waiting for the agent's ownership.
    private var mailboxCarriedHolds: [UUID: MailboxCarriedHold] = [:]
    private var mailboxCarriedClaims: [UUID: (registration: MailboxNativeDoorbell.Registration, ids: [String], until: Date)] = [:]
    /// C11H-117: the last hc status evidence for a local terminal with an agent in front.
    private(set) var hcLocalMailboxStatus: [UUID: HCLocalStatusEvidence] = [:]
    /// C11H-237: since when the journal last showed each panel's turn open
    /// (absent: not open), so its close looks at held mail once.
    private var mailboxJournalTurnOpenSince: [UUID: Date] = [:]
    /// C11H-237: when the journal last recorded that panel's turn closing
    /// (the closing hook's own time, never later than its commit), the stamp
    /// a remote confirmation's idle edge carries.
    private var mailboxJournalTurnEndedAt: [UUID: Date] = [:]
    /// C11H-237: why each panel's waiting mail is not rung yet, for `fleet`.
    private(set) var mailboxWaitByPanel: [UUID: MailboxStdinDelivery.GateHold] = [:]
    /// C11-712: when each panel's turn-unknown hold began (`MailboxIdleScreen.holdClock`).
    private var mailboxTurnUnknownClock: [UUID: MailboxIdleScreen.HoldClock] = [:]

    /// The kernel reads behind the doorbell's owner check. Live in production.
    var mailboxKernel: MailboxAgentForeground.Kernel = .live
    /// C11H-238: the last ownership probe per local hc agent panel.
    private(set) var hcLocalOwnership = HCLocalOwnershipTracker()
    /// Test seam: runs a probe (`compute`, off main in production) and hands
    /// its verdict to `deliver` (on main), when and where the test decides.
    var hcLocalOwnershipRunForTesting: ((_ compute: @escaping () -> HCLocalOwnershipVerdict,
                                         _ deliver: @escaping (HCLocalOwnershipVerdict) -> Void) -> Void)?
    /// Test seams for the ring path; nil in production.
    var mailboxDoorbellScreenForTesting: ((UUID) -> PromptInputState?)?
    /// C11-712 test seam: what the doorbell's screen read says about a live turn. Unset, a seamed screen
    /// reads as idle.
    var mailboxDoorbellIdleScreenForTesting: ((UUID) -> MailboxIdleScreen.Verdict?)?
    var onMailboxDoorbellRingForTesting: ((UUID) -> Void)?
    /// C11-748 test seams: the composer text a seamed screen's draft holds; the panel's count of other
    /// writers' writes; and each Return a look asks for on a line already in the composer.
    var mailboxDoorbellComposerForTesting: ((UUID) -> String?)?
    var mailboxOthersCountForTesting: ((UUID) -> UInt64?)?
    var onMailboxStrandedReturnForTesting: ((UUID) -> Void)?
    /// C11H-237: each `doorbell_recheck` reason a closed gate logs.
    var onMailboxRecheckForTesting: ((UUID, String) -> Void)?
    var mailboxJournalSnapshotForTesting: ((UUID) -> JournalSnapshot?)?
    var journalAppendForTesting: ((JournalDraft) -> Void)?
    var mailboxComposerReadForTesting: ((UUID) -> (region: PromptRegionSnapshot, state: PromptInputState)?)?
    var mailboxNoOpReturnCheckForTesting: ((UUID, MailboxNoOpReturn.Probe) -> Void)?
    /// C11H-304: makes every terminal panel read as headless (no screen), with this as hc's record of it.
    var mailboxHeadlessRecordForTesting: ((UUID) -> HCTerminalRecord?)?
    /// C11H-304: whether a panel has no screen, ahead of every other rule.
    var mailboxIsHeadlessForTesting: ((UUID) -> Bool)?
    /// C11H-304: each doorbell row as it is written (envelope id, outcome, reason, why), dispatcher or not.
    var onMailboxDoorbellRowForTesting: ((String, MailboxDispatchLog.HandlerOutcome, String, String?) -> Void)?
    /// C11H-306: stands in for hc's paint of a headless panel's screen, read afresh on every composer read. The
    /// real replay and classifier run on it.
    var mailboxHeadlessPaintForTesting: ((UUID) -> Result<HCComposerPaint, HCComposerReadFailure>)?
    /// C11H-306: scales every scheduled doorbell look (the held series, rechecks), so a test runs the real timers
    /// in milliseconds; and each look as it is scheduled, with its unscaled delay.
    var mailboxDoorbellDelayScaleForTesting: Double?
    var onMailboxDoorbellRecheckScheduledForTesting: ((UUID, TimeInterval) -> Void)?
    /// C11H-306: a test workspace has no dispatcher to confirm its queued mail is still in the inbox; this treats
    /// it as there, so a held look plans its next look as it does with one.
    var mailboxQueueLiveWithoutDispatcherForTesting = false
    /// C11H-445: the mailbox state folder a test workspace (no dispatcher) rescans.
    var mailboxStateURLForTesting: URL?
    /// C11H-445: each inbox rescan that queued mail (panel, envelopes queued).
    var onMailboxInboxRescanForTesting: ((UUID, Int) -> Void)?
    /// C11H-306: the last composer read of each headless panel, and the reads in flight.
    private var mailboxHeadlessComposerReads: [UUID: MailboxHeadlessComposerRead] = [:]
    private var mailboxHeadlessComposerReadsInFlight: Set<UUID> = []
    /// C11H-346 test seam: a composer read `startMailboxHeadlessComposerRead` began is still under way. The look its
    /// completion runs happens in the same main-actor turn that clears it.
    var mailboxHeadlessComposerReadInFlightForTesting: Bool { !mailboxHeadlessComposerReadsInFlight.isEmpty }
    /// C11H-123: the status word each remote terminal's core reports now,
    /// whether or not it was a turn edge.
    private var hcRemoteReportedStatus: [UUID: String] = [:]

    /// The journal's view of a panel's agent, as the doorbell reads it.
    func mailboxJournalSnapshot(_ surfaceId: UUID) -> JournalSnapshot? {
        if let seam = mailboxJournalSnapshotForTesting { return seam(surfaceId) }
        return JournalCoordinator.shared.snapshot(panelID: surfaceId)
    }

    private var hcRemoteMailboxStatus: [UUID: String] = [:]
    /// C11-751: the panels whose journal held a dialog open at its last projection.
    private var mailboxJournalAskOpen: Set<UUID> = []
    /// C11H-237: when c11 recorded each remote terminal's current word.
    private var hcRemoteMailboxStatusSince: [UUID: Date] = [:]
    @Published private(set) var pinnedPanelIds: Set<UUID> = []
    @Published private(set) var manualUnreadPanelIds: Set<UUID> = []
    private var manualUnreadMarkedAt: [UUID: Date] = [:]
    /// When each surface entered the state its tab sheet row shows (working,
    /// waiting, flagged, idle, cold). Written at the transitions the workspace
    /// already sees; not published, nothing renders from it directly.
    var panelSheetStatusEntered: [UUID: PanelSheetStatusEntry] = [:]
    nonisolated private static let manualUnreadFocusGraceInterval: TimeInterval = 0.2
    nonisolated private static let manualUnreadClearDelayAfterFocusFlash: TimeInterval = 0.2
    @Published var statusEntries: [String: SidebarStatusEntry] = [:]
    @Published var metadataBlocks: [String: SidebarMetadataBlock] = [:]
    @Published var logEntries: [SidebarLogEntry] = []
    @Published var progress: SidebarProgressState?
    /// TEL-4: per-surface derived-liveness state, the @Published bridge the
    /// sidebar observes. Written by `setDerivedActivity` (which
    /// `SurfaceLivenessDeriver` calls from the derived-liveness backend) and
    /// pruned alongside the other per-surface metadata. Absence of a key means
    /// "no derived signal yet."
    @Published var derivedActivityByPanel: [UUID: SidebarActivityState] = [:]
    /// Main-actor render cache for canonical attention metadata. The metadata
    /// store remains authoritative; views consume this immutable projection.
    @Published private(set) var attentionByPanel: [UUID: PanelAttentionSnapshot] = [:]
    /// Owner display names precomputed by `PanelAttentionService`; view bodies
    /// never resolve a delegate across workspace boundaries.
    @Published private(set) var delegationOwnerTitlesByPanel: [UUID: String] = [:]
    /// Delegate hops per delegated panel, read from `PanelAttentionIndex` so
    /// view bodies never walk a lineage across workspace boundaries.
    @Published private(set) var delegationDepthByPanel: [UUID: Int] = [:]
    /// Live-agent dormancy is a reversible presentation projection, kept
    /// separate from the durable working/idle metadata truth.
    @Published private(set) var coldAgentSurfaceIds: Set<UUID> = []
    /// Resting agents (cold or waiting) whose prompt cache expired, as the
    /// liveness sweep last published. Published so the sidebar re-renders
    /// when the cause of a cold mark changes; the color and text themselves
    /// are resolved from the cache.
    @Published private(set) var promptCacheExpiredAgentIds: Set<UUID> = []
    /// Foreground-process classifications from `AgentDetector`. Durable
    /// `terminal_type` metadata describes resumable identity; this live map
    /// decides whether that identity is currently an agent or a plain shell.
    @Published private(set) var detectedTerminalTypesByPanel: [UUID: String] = [:]
    @Published var gitBranch: SidebarGitBranchState?
    @Published var panelGitBranches: [UUID: SidebarGitBranchState] = [:]
    /// C11-104 — per-panel resolved worktree+branch context for the
    /// sidebar chips. Written by `TabManager.applyWorkspaceGitMetadataSnapshot`
    /// from the off-main probe. Nil signals "not a git directory."
    @Published var panelGitContexts: [UUID: ResolvedGitContext?] = [:]
    @Published var pullRequest: SidebarPullRequestState?
    @Published var panelPullRequests: [UUID: SidebarPullRequestState] = [:]
    @Published var panelListeningPorts: [UUID: [Int]] = [:]
    @Published var remoteConfiguration: WorkspaceRemoteConfiguration? {
        didSet { refreshMissionObservation() }
    }
    @Published var remoteConnectionState: WorkspaceRemoteConnectionState = .disconnected
    @Published var remoteConnectionDetail: String?
    @Published var remoteDaemonStatus: WorkspaceRemoteDaemonStatus = WorkspaceRemoteDaemonStatus()
    @Published var remoteDetectedPorts: [Int] = []
    @Published var remoteForwardedPorts: [Int] = []
    @Published var remotePortConflicts: [Int] = []
    @Published var remoteProxyEndpoint: BrowserProxyEndpoint?
    @Published var remoteHeartbeatCount: Int = 0
    @Published var remoteLastHeartbeatAt: Date?
    @Published var listeningPorts: [Int] = []
    @Published private(set) var activeRemoteTerminalSessionCount: Int = 0
    var panelTTYNames: [UUID: String] = [:]
    private var remoteSessionController: WorkspaceRemoteSessionController?
    fileprivate var activeRemoteSessionControllerID: UUID?
    private var remoteLastErrorFingerprint: String?
    private var remoteLastDaemonErrorFingerprint: String?
    private var remoteLastPortConflictFingerprint: String?
    private var activeRemoteTerminalSurfaceIds: Set<UUID> = []

    private static let remoteErrorStatusKey = "remote.error"
    private static let remotePortConflictStatusKey = "remote.port_conflicts"
    private static let remoteHeartbeatDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private var panelShellActivityStates: [UUID: PanelShellActivityState] = [:]
    /// When each panel's shell last started or finished a command (tab sheet
    /// `active` for plain terminals). Plain store, not published.
    var panelShellEdgeAt: [UUID: Date] = [:]
    /// C11H-196: the last idle-prompt report per panel, repeated reports included.
    var panelPromptIdleReportAt: [UUID: Date] = [:]
    /// C11H-272: the empty prompt (its epoch) a live-shell resume was last
    /// typed at, per panel; the next one waits for a newer empty prompt.
    var panelLiveShellResumePrompt: [UUID: Date] = [:]
    /// How many resume decisions each panel got this launch (C11H-196: one per
    /// ended terminal; ~26k for 38 panels was the decision loop).
    private(set) var resumeDecisionCounts: [UUID: Int] = [:]
    /// What this launch did with each restored agent panel (C11-468).
    private(set) var launchResumeOutcomes: [UUID: LaunchResumeOutcome] = [:] {
        didSet { reportLaunchResumeOutcomes(since: oldValue) }
    }

    /// C11H-38: tell the launch banner what changed. It only reads.
    private func reportLaunchResumeOutcomes(since old: [UUID: LaunchResumeOutcome]) {
        for (panelId, outcome) in launchResumeOutcomes where old[panelId] != outcome {
            switch outcome {
            case .awaitingScrape:
                continue
            case .resumed:
                LaunchResumeReport.shared.record(panelID: panelId, outcome: .resumed)
            case .skipped(_, let reason):
                LaunchResumeReport.shared.record(panelID: panelId, outcome: .skipped(
                    workspaceTitle: title,
                    panelTitle: panels[panelId]?.displayTitle ?? panelId.uuidString,
                    reason: reason))
            case .kept:
                LaunchResumeReport.shared.record(panelID: panelId, outcome: .kept)
            }
        }
    }
    private var hcResumeSubscriptions: [UUID: AnyCancellable] = [:]
    private var launchRestoreMarks = LaunchRestoreMarks()
    private var hcRecoveryTasks: [UUID: Task<Void, Never>] = [:]
    /// C11H-203: panels whose resume is being submitted (checked and typed).
    /// Another trigger meanwhile (an inventory revision, an idle-prompt
    /// report) is the same plan and must not start a second try, whose dedup
    /// refusal would read as a failure.
    private var resumeSubmissionsInFlight: Set<UUID> = []

    /// Test seam: what restoring the launch's snapshot does for a terminal
    /// (C11H-38), so its startup resolution is launch-scoped.
    func markLaunchRestoredForTesting(_ panelID: UUID) { launchRestoreMarks.mark(panelID) }

    func prepareForEndAllSessions(_ panelIDs: [UUID]) {
        for panelID in panelIDs {
            hcRecoveryTasks.removeValue(forKey: panelID)?.cancel()
            HCHostEndResumeQueue.shared.cancel(panelID: panelID)
            if let terminal = panels[panelID] as? TerminalPanel,
               terminal.hcIdentity?.persistence == .persistent {
                terminal.pendingHCConversationRecovery = nil
                terminal.retainsAfterEndAllSessions = true
                // C11H-434: the kept panel says End All ended it.
                terminal.hcRequestedEnd = .endAll
                // C11H-196: the operator ended it on purpose; no restore record.
                terminal.hcHostEnd = nil
            }
        }
    }

    func retainsEndedPanelAfterEndAll(_ panelID: UUID) -> Bool {
        (panels[panelID] as? TerminalPanel)?.retainsAfterEndAllSessions == true
    }
    /// Per-tab queue of framed `<c11-msg>` blocks that arrived while the
    /// recipient was busy, plus the agent turn edges that gate them. Flushed
    /// at an agent's prompt edge or a shell's return to `.promptIdle` (see
    /// `flushBufferedMailboxStdin`). Main-actor-confined.
    private let mailboxStdinState = MailboxStdinBufferStore()
#if DEBUG
    /// Test input seam for the real detach/attach path; no alternate delivery.
    var debugMailboxStdinState: MailboxStdinBufferStore { mailboxStdinState }
#endif
    /// One quiet-window recheck per panel. A newer defer replaces the token
    /// so only the latest wait fires.
    private var mailboxDoorbellDeferTokens: [UUID: UUID] = [:]
    /// C11-748: when each scheduled look is due, by its token. An entry goes when its timer fires, whatever
    /// became of the token, so one that moved away or was replaced is never read and never kept.
    private var mailboxDoorbellDeferDue: [UUID: Date] = [:]
    /// Last hold reason logged for an envelope. A recheck of the same hold
    /// does not log again. A ring or a different hold does.
    private var mailboxDoorbellLastReason: [String: String] = [:]
    private var mailboxNativeFallback: [UUID: MailboxNativeDoorbell.Fallback] = [:]
    private var mailboxNativeIdentity: [UUID: UUID] = [:]
    private var mailboxNativeProcessIdentity: [UUID: MailboxStdinBuffer.AgentProcess] = [:]
    private var mailboxNativeCovered: [UUID: Set<String>] = [:]
    private var mailboxNativeInFlight: [UUID: UUID] = [:]
    private var mailboxNativeAttempts: [UUID: MailboxNativeDoorbell.Attempt] = [:]
    /// Async work belongs to the terminal, not to the workspace it started in.
    /// A move changes this weak receiver while preserving the outstanding
    /// transaction, so its completion cannot strand or duplicate an invitation.
    @MainActor
    final class MailboxDoorbellOwner {
        weak var workspace: Workspace?
        init(_ workspace: Workspace) { self.workspace = workspace }
    }
    private var mailboxDoorbellOwners: [UUID: MailboxDoorbellOwner] = [:]

    struct MailboxPanelTransfer {
        let buffer: MailboxStdinBuffer.PanelState
        let ledger: MailboxDoorbell.Ledger
        let owner: MailboxDoorbellOwner
        let recheckToken: UUID?
        let reasons: [String: String]
        let nativeFallback: MailboxNativeDoorbell.Fallback?
        let nativeIdentity: UUID?
        let nativeProcess: MailboxStdinBuffer.AgentProcess?
        let nativeCovered: Set<String>?
        let nativeInFlight: UUID?
        let nativeAttempt: MailboxNativeDoorbell.Attempt?
    }

    private func mailboxDoorbellOwner(surfaceId: UUID) -> MailboxDoorbellOwner {
        if let owner = mailboxDoorbellOwners[surfaceId] { return owner }
        let owner = MailboxDoorbellOwner(self)
        mailboxDoorbellOwners[surfaceId] = owner
        return owner
    }

    /// One delivery's screen read, shared by the two closures `deliver` calls.
    private final class MailboxDoorbellCaptureNote {
        var failed = false
        var stranded = false
    }
    /// PIDs associated with agent status entries (e.g. claude_code), keyed by status key.
    /// Used for stale-session detection: if the PID is dead, the status entry is cleared.
    var agentPIDs: [String: pid_t] = [:]
    /// Runtime-only attribution for the currently registered PID. Unknown
    /// attribution must never clear a sibling tab's attention.
    private var agentPIDPanels: [String: (pid: pid_t, panelId: UUID)] = [:]

    func registerAgentPID(_ pid: pid_t, key: String, panelId: UUID?) {
        agentPIDs[key] = pid
        if let panelId, panels[panelId] != nil {
            agentPIDPanels[key] = (pid, panelId)
        } else {
            agentPIDPanels.removeValue(forKey: key)
        }
    }

    @discardableResult
    func removeAgentPID(key: String) -> UUID? {
        let pid = agentPIDs.removeValue(forKey: key)
        let association = agentPIDPanels.removeValue(forKey: key)
        guard let association, association.pid == pid else { return nil }
        return association.panelId
    }

    func clearAgentPIDs() {
        agentPIDs.removeAll()
        agentPIDPanels.removeAll()
    }
    private var restoredTerminalScrollbackByPanelId: [UUID: String] = [:]

    private static func isProxyOnlyRemoteError(_ detail: String) -> Bool {
        let lowered = detail.lowercased()
        return lowered.contains("remote proxy")
            || lowered.contains("proxy_unavailable")
            || lowered.contains("local daemon proxy")
            || lowered.contains("proxy failure")
            || lowered.contains("daemon transport")
    }

    private var preservesSSHTerminalConnection: Bool {
        activeRemoteTerminalSessionCount > 0
            && remoteConfiguration?.terminalStartupCommand?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private var hasProxyOnlyRemoteSidebarError: Bool {
        guard let entry = statusEntries[Self.remoteErrorStatusKey]?.value else { return false }
        return entry.lowercased().contains("remote proxy unavailable")
    }

    var focusedSurfaceId: UUID? { focusedPanelId }
    private var processTitle: String
    private var stableDefaultTitle: String?

    private enum PanelKind {
        static let terminal = "terminal"
        static let browser = "browser"
        static let markdown = "markdown"
    }

    enum PanelShellActivityState: String {
        case unknown
        case promptIdle
        case commandRunning
    }

    nonisolated static func resolveCloseConfirmation(
        shellActivityState: PanelShellActivityState?,
        fallbackNeedsConfirmClose: Bool
    ) -> Bool {
        switch shellActivityState ?? .unknown {
        case .promptIdle:
            return false
        case .commandRunning:
            return true
        case .unknown:
            return fallbackNeedsConfirmClose
        }
    }

    // MARK: - Initialization

    private static func currentSplitButtonTooltips() -> BonsplitConfiguration.SplitButtonTooltips {
        BonsplitConfiguration.SplitButtonTooltips(
            // §5.3 v1: the A-button tooltip carries the resolved default config's
            // name · model · effort (C11-179), read from the saved-config library
            // and resolved through the overlay for the display axes.
            newAgent: KeyboardShortcutSettings.Action.newAgent.tooltip(
                DefaultAgentResolver.resolvedDefaultTooltip(
                    userDefault: DefaultAgentConfigStore.shared.current
                )
            ),
            chooseAgent: String(localized: "workspace.tooltip.chooseAgent", defaultValue: "Choose Agent to Launch…"),
            newTerminal: KeyboardShortcutSettings.Action.newSurface.tooltip(
                String(localized: "workspace.tooltip.newTerminal", defaultValue: "New Terminal")
            ),
            newBrowser: KeyboardShortcutSettings.Action.openBrowser.tooltip(
                String(localized: "workspace.tooltip.newBrowser", defaultValue: "New Browser")
            ),
            newMarkdown: String(localized: "workspace.tooltip.newMarkdown", defaultValue: "New Markdown"),
            splitRight: KeyboardShortcutSettings.Action.splitRight.tooltip(
                String(localized: "workspace.tooltip.splitRight", defaultValue: "Split Right")
            ),
            splitDown: KeyboardShortcutSettings.Action.splitDown.tooltip(
                String(localized: "workspace.tooltip.splitDown", defaultValue: "Split Down")
            ),
            newTab: String(localized: "workspace.tooltip.newTab", defaultValue: "New Panel"),
            closePane: String(localized: "workspace.tooltip.closePane", defaultValue: "Close Area")
        )
    }

    private static func bonsplitAppearance(from config: GhosttyConfig) -> BonsplitConfiguration.Appearance {
        bonsplitAppearance(
            from: config.backgroundColor,
            backgroundOpacity: config.backgroundOpacity,
            context: nil,
            tokens: ChromeScaleTokens.resolved(from: .standard)
        )
    }

    static func bonsplitChromeHex(backgroundColor: NSColor, backgroundOpacity: Double) -> String {
        let themedColor = GhosttyBackgroundTheme.color(
            backgroundColor: backgroundColor,
            opacity: backgroundOpacity
        )
        let includeAlpha = themedColor.alphaComponent < 0.999
        return themedColor.hexString(includeAlpha: includeAlpha)
    }

    nonisolated static func resolvedChromeColors(
        from backgroundColor: NSColor
    ) -> BonsplitConfiguration.Appearance.ChromeColors {
        .init(backgroundHex: backgroundColor.hexString())
    }

    /// Dark blue: the cold line of an agent whose prompt cache expired, so the
    /// next message re-caches its whole context. Darker than the generic flag
    /// (`#9D8AD9`) so the two differ in lightness as well as hue; each theme's
    /// value keeps a 2pt line above 3:1 against its chrome (dark: up to #3A3A3A).
    nonisolated static func promptCacheColdHex(lightBackground: Bool) -> String {
        lightBackground ? "#2C5597" : "#5287D6"
    }

    /// The cold line in the active theme's `states.cold`, else c11's blue.
    nonisolated static func promptCacheColdHex(lightBackground: Bool, states: ThemeStatePalette) -> String {
        states.cold ?? promptCacheColdHex(lightBackground: lightBackground)
    }

    /// The mark's recolor: a named flag uses its adaptive token, generic flag
    /// stays violet, then cache blue; nil keeps the lifecycle color.
    /// Delegation never recolors a mark; its baseline carries lineage
    /// (`ActivityMarkTint`).
    nonisolated static func activityColorOverrideHex(
        isFlagged: Bool,
        promptCacheExpired: Bool,
        lightBackground: Bool,
        flagKind: PanelFlagKind? = nil,
        usageLimited: Bool = false,
        states: ThemeStatePalette = .unset
    ) -> String? {
        // A schema-2 theme recolors the generic flag, usage limit and cold line;
        // named flag kinds keep their registry colors, and which tint wins is c11's.
        switch ActivityMarkTint.resolve(flagged: isFlagged, promptCacheExpired: promptCacheExpired, usageLimited: usageLimited) {
        case .flag: return flagKind?.colorHex(lightBackground: lightBackground) ?? states.flag ?? "#9D8AD9"
        case .usageLimit: return states.usageLimit ?? (lightBackground ? "#B42318" : "#FF6B6B")
        case .promptCacheCold: return promptCacheColdHex(lightBackground: lightBackground, states: states)
        case .lifecycle: return nil
        }
    }

    /// Agent-state palette shared by sidebar workspace pulse marks, the card
    /// agent rollup bar, and bonsplit surface-tab activity chips.
    ///
    /// Working is yellow, waiting is white, done (idle) stays gray (Atin,
    /// C11H-344). Working is the one chromatic lifecycle colour; waiting is
    /// the highest-contrast neutral (white on dark chrome, near-black on
    /// light); idle and cold recede through gray. Two modifiers recolor a
    /// mark: a flag kind (or generic violet) wins, then blue on a cold mark
    /// whose prompt cache expired. Delegates keep these colors and draw a
    /// lineage baseline instead.
    nonisolated static func resolvedSurfaceTabActivityColors(
        from backgroundColor: NSColor,
        states: ThemeStatePalette = .unset
    ) -> BonsplitConfiguration.Appearance.TabActivityColors {
        resolvedSurfaceTabActivityColors(lightBackground: backgroundColor.isLightColor, states: states)
    }

    /// The same palette for a known chrome slot.
    nonisolated static func resolvedSurfaceTabActivityColors(
        lightBackground: Bool,
        states: ThemeStatePalette = .unset
    ) -> BonsplitConfiguration.Appearance.TabActivityColors {
        var colors = defaultSurfaceTabActivityColors(lightBackground: lightBackground)
        // A schema-2 theme's `[states]` replaces the ramp colour by colour.
        // `states.cold` is the cache-cold line (`promptCacheColdHex`); the
        // dormant gray of an agent with no cache data stays c11's.
        colors.runningHex = states.running ?? colors.runningHex
        colors.idleHex = states.idle ?? colors.idleHex
        colors.waitingHex = states.waiting ?? colors.waitingHex
        colors.waitingInkHex = states.waitingInk ?? colors.waitingInkHex
        return colors
    }

    /// c11's lifecycle colours before any theme `[states]`, for one chrome slot.
    nonisolated static func defaultSurfaceTabActivityColors(
        lightBackground: Bool
    ) -> BonsplitConfiguration.Appearance.TabActivityColors {
        lightBackground
            ? .init(
                runningHex: "#9B7415",
                idleHex: "#585D66",
                coldHex: "#8D939C",
                waitingHex: "#1D2024",
                waitingInkHex: "#FFFDF8"
            )
            : .init(
                runningHex: "#D0AA45",
                idleHex: "#9AA0A9",
                coldHex: "#62676F",
                waitingHex: "#E8E8E8",
                waitingInkHex: "#08090B"
            )
    }

    /// Resolved theme-aware divider presentation for bonsplit. `borderHex` encodes
    /// RGBA so the alpha from `$workspaceColor.mix(...)` survives into bonsplit.
    private struct BonsplitDividerResolution {
        var borderHex: String?
        var thicknessPt: CGFloat?
    }

    private static func resolvedDividerPresentation(
        context: ThemeContext?
    ) -> BonsplitDividerResolution {
        guard let context else { return BonsplitDividerResolution() }
        let manager = ThemeManager.shared
        guard manager.isEnabled else { return BonsplitDividerResolution() }

        let color: NSColor? = manager.resolve(.dividers_color, context: context)
        let thickness: CGFloat? = manager.resolve(.dividers_thicknessPt, context: context)

        return BonsplitDividerResolution(
            borderHex: color?.hexString(includeAlpha: (color?.alphaComponent ?? 1.0) < 0.999),
            thicknessPt: thickness
        )
    }

    private static func resolvedActiveIndicatorHex(context: ThemeContext?) -> String? {
        guard let context else { return nil }
        let manager = ThemeManager.shared
        guard manager.isEnabled else { return nil }
        guard let color: NSColor = manager.resolve(.tabBar_activeIndicator, context: context) else {
            return nil
        }
        return color.hexString(includeAlpha: color.alphaComponent < 0.999)
    }

    private static func bonsplitAppearance(
        from backgroundColor: NSColor,
        backgroundOpacity: Double,
        context: ThemeContext?,
        tokens: ChromeScaleTokens = .standard
    ) -> BonsplitConfiguration.Appearance {
        let divider = resolvedDividerPresentation(context: context)
        let activeIndicatorHex = resolvedActiveIndicatorHex(context: context)
        var appearance = BonsplitConfiguration.Appearance(
            splitButtonTooltips: Self.currentSplitButtonTooltips(),
            enableAnimations: false,
            chromeColors: .init(
                backgroundHex: Self.bonsplitChromeHex(
                    backgroundColor: backgroundColor,
                    backgroundOpacity: backgroundOpacity
                ),
                borderHex: divider.borderHex,
                activeIndicatorHex: activeIndicatorHex
            ),
            tabActivityColors: Self.resolvedSurfaceTabActivityColors(from: backgroundColor),
            dividerStyle: .init(thicknessPt: divider.thicknessPt)
        )
        Self.applyChromeScale(tokens, to: &appearance)
        return appearance
    }

    /// Pure helper. No `GhosttyApp.shared`, no `UserDefaults`, no
    /// `NotificationCenter` — just in/out value-type mutation. Both the static
    /// factory and the live-update path call this so behavior is identical and
    /// testable in isolation. (C11-6)
    ///
    /// `nonisolated` because the function touches no main-actor state — pure
    /// value-type mutation — so the actor inheritance from `Workspace` is
    /// incidental, not load-bearing. Without this, `WorkspaceApplyChromeScaleTests`
    /// fails to compile under Swift 6 strict concurrency: XCTestCase methods
    /// are non-main-actor by default, and calling a `@MainActor`-isolated
    /// static method from a synchronous context is a compile error.
    nonisolated static func applyChromeScale(
        _ tokens: ChromeScaleTokens,
        to appearance: inout BonsplitConfiguration.Appearance
    ) {
        appearance.tabBarHeight              = tokens.surfaceTabBarHeight
        appearance.tabTitleFontSize          = tokens.surfaceTabTitle
        appearance.tabMinWidth               = tokens.surfaceTabMinWidth
        appearance.tabMaxWidth               = tokens.surfaceTabMaxWidth
        appearance.tabIconSize               = tokens.surfaceTabIcon
        appearance.tabItemHeight             = tokens.surfaceTabItemHeight
        appearance.tabHorizontalPadding      = tokens.surfaceTabHorizontalPadding
        appearance.tabCloseIconSize          = tokens.surfaceTabCloseIconSize
        appearance.tabContentSpacing         = tokens.surfaceTabContentSpacing
        appearance.tabDirtyIndicatorSize     = tokens.surfaceTabDirtyIndicatorSize
        appearance.tabNotificationBadgeSize  = tokens.surfaceTabNotificationBadgeSize
        appearance.tabActiveIndicatorHeight  = tokens.surfaceTabActiveIndicatorHeight
        appearance.splitToolbarButtonIconSize  = tokens.splitToolbarButtonIcon
        appearance.splitToolbarButtonFrameSize = tokens.splitToolbarButtonFrame
        appearance.splitToolbarSeparatorHeight = tokens.splitToolbarSeparatorHeight
    }

    /// Live-update path for chrome-scale changes. Mirrors `applyGhosttyChrome`'s
    /// shape: pull current appearance, mutate via the pure helper, no-op guard
    /// across every routed knob, then assign back. Called by the KVO observer
    /// on `UserDefaults.standard.chromeScalePreset`. (C11-6)
    func applyChromeScale(reason: String = "unspecified") {
        let tokens = ChromeScaleTokens.resolved(from: .standard)
        var next = bonsplitController.configuration.appearance
        Workspace.applyChromeScale(tokens, to: &next)
        let current = bonsplitController.configuration.appearance
        let unchanged =
            current.tabBarHeight              == next.tabBarHeight &&
            current.tabTitleFontSize          == next.tabTitleFontSize &&
            current.tabMinWidth               == next.tabMinWidth &&
            current.tabMaxWidth               == next.tabMaxWidth &&
            current.tabIconSize               == next.tabIconSize &&
            current.tabItemHeight             == next.tabItemHeight &&
            current.tabHorizontalPadding      == next.tabHorizontalPadding &&
            current.tabCloseIconSize          == next.tabCloseIconSize &&
            current.tabContentSpacing         == next.tabContentSpacing &&
            current.tabDirtyIndicatorSize     == next.tabDirtyIndicatorSize &&
            current.tabNotificationBadgeSize  == next.tabNotificationBadgeSize &&
            current.tabActiveIndicatorHeight  == next.tabActiveIndicatorHeight &&
            current.splitToolbarButtonIconSize  == next.splitToolbarButtonIconSize &&
            current.splitToolbarButtonFrameSize == next.splitToolbarButtonFrameSize &&
            current.splitToolbarSeparatorHeight == next.splitToolbarSeparatorHeight
        guard !unchanged else { return }
        var nextConfiguration = bonsplitController.configuration
        nextConfiguration.appearance = next
        bonsplitController.configuration = nextConfiguration
    }

    /// Live-update path for the surface-availability toggles. Pulls the current
    /// Bonsplit configuration, recomputes the Browser / Markdown spawn-button
    /// visibility from `SurfaceTypeAvailability`, and reassigns only on a real
    /// change so redundant toggles don't churn the configuration. Existing
    /// surfaces are untouched — this only governs the spawn affordances.
    func applySurfaceAvailability() {
        let browserOn = PanelTypeAvailability.isEnabled(.browser)
        let markdownOn = PanelTypeAvailability.isMarkdownSpawnButtonVisible()
        var next = bonsplitController.configuration
        guard next.showsBrowserSpawnButton != browserOn
            || next.showsMarkdownSpawnButton != markdownOn else { return }
        next.showsBrowserSpawnButton = browserOn
        next.showsMarkdownSpawnButton = markdownOn
        bonsplitController.configuration = next
    }

    /// Live-update path for the "Show surface IDs in tab titles" toggle.
    /// Flips `Appearance.showTabOrdinals`; tabs already carry their
    /// `displayOrdinal`, so the prefix appears/disappears in a single
    /// configuration reassignment with no title re-push.
    func applyPanelOrdinalDisplay() {
        let showIds = PanelOrdinalDisplaySettings.showsSurfaceIds()
        var next = bonsplitController.configuration
        guard next.appearance.showTabOrdinals != showIds else { return }
        next.appearance.showTabOrdinals = showIds
        bonsplitController.configuration = next
    }

    /// Live-update path for the Tab layout setting (Tabs | Rail).
    func applyPanelLayout() {
        let layout = PanelLayoutSettings.bonsplitLayout(PanelLayoutSettings.mode())
        var next = bonsplitController.configuration
        guard next.appearance.tabLayout != layout else { return }
        next.appearance.tabLayout = layout
        bonsplitController.configuration = next
        PanelRailTipCenter.shared.scheduleRefresh()
    }

    func applyGhosttyChrome(from config: GhosttyConfig, reason: String = "unspecified") {
        applyGhosttyChrome(
            backgroundColor: config.backgroundColor,
            backgroundOpacity: config.backgroundOpacity,
            reason: reason
        )
    }

    func applyGhosttyChrome(backgroundColor: NSColor, backgroundOpacity: Double, reason: String = "unspecified") {
        var nextHex = Self.bonsplitChromeHex(
            backgroundColor: backgroundColor,
            backgroundOpacity: backgroundOpacity
        )
        let useThemeM1bPath = ThemeAppStorage.bool(
            forKey: ThemeAppStorage.Keys.m1bBonsplitAppearanceMigrated,
            default: false
        ) || ThemeManager.shared.themeOwnsChrome(windowThemeName: windowThemeName)

        // Theme-resolved divider presentation threads through the M2a bonsplit
        // `DividerStyle` seam. Resolution uses the workspace's current `customColor`
        // so `$workspaceColor.mix($background, 0.65)` picks up the live tint.
        var nextBorderHex: String? = nil
        var nextThicknessPt: CGFloat? = nil
        var nextActiveIndicatorHex: String? = nil
        var nextStrip = ThemeStripStyle.unset
        var nextStates = ThemeStatePalette.unset
        if ThemeManager.shared.isEnabled {
            let context = ThemeManager.shared.makeContext(
                workspaceColor: customColor,
                colorScheme: ThemeManager.currentColorScheme(),
                windowThemeName: windowThemeName
            )
            nextStrip = ThemeStripStyle.current(context: context, themedPathLive: useThemeM1bPath)
            nextStates = ThemeStatePalette.current(context: context)
            if useThemeM1bPath,
               let themed: NSColor = ThemeManager.shared.resolve(.tabBar_background, context: context) {
                nextHex = themed.hexString(includeAlpha: themed.alphaComponent < 0.999)
            }
            if let dividerColor: NSColor = ThemeManager.shared.resolve(.dividers_color, context: context) {
                nextBorderHex = dividerColor.hexString(includeAlpha: dividerColor.alphaComponent < 0.999)
            }
            nextThicknessPt = ThemeManager.shared.resolve(.dividers_thicknessPt, context: context)
            if let activeIndicatorColor: NSColor = ThemeManager.shared.resolve(.tabBar_activeIndicator, context: context) {
                nextActiveIndicatorHex = activeIndicatorColor.hexString(includeAlpha: activeIndicatorColor.alphaComponent < 0.999)
            }
        }

        let currentAppearance = bonsplitController.configuration.appearance
        let currentChromeColors = currentAppearance.chromeColors
        let currentActivityColors = currentAppearance.tabActivityColors
        let nextActivityColors = Self.resolvedSurfaceTabActivityColors(
            from: NSColor(hex: nextHex) ?? backgroundColor,
            states: nextStates
        )
        let currentThickness = currentAppearance.dividerStyle.thicknessPt

        // No-op guard spans background, divider color, divider thickness, and
        // active tab indicator so
        // rapid `customColorDidChange` / `ghosttyDefaultBackgroundDidChange` fires don't cause
        // redundant chrome mutations. Each axis is compared independently — any drift on any
        // axis triggers the update.
        let backgroundMatches = currentChromeColors.backgroundHex == nextHex
        let borderMatches = currentChromeColors.borderHex == nextBorderHex
        let thicknessMatches = currentThickness == nextThicknessPt
        let activeIndicatorMatches = currentChromeColors.activeIndicatorHex == nextActiveIndicatorHex
        let activityColorsMatch =
            currentActivityColors.runningHex == nextActivityColors.runningHex &&
            currentActivityColors.idleHex == nextActivityColors.idleHex &&
            currentActivityColors.coldHex == nextActivityColors.coldHex &&
            currentActivityColors.waitingHex == nextActivityColors.waitingHex &&
            currentActivityColors.waitingInkHex == nextActivityColors.waitingInkHex
        let stripMatches = ThemeStripStyle(appearance: currentAppearance) == nextStrip
            && currentChromeColors.notificationHex == nextStates.notification
        let statesMatch = themeStatePalette == nextStates
        let isNoOp = backgroundMatches && borderMatches && thicknessMatches && activeIndicatorMatches
            && activityColorsMatch && stripMatches && statesMatch

        if GhosttyApp.shared.backgroundLogEnabled {
            let currentBackgroundHex = currentChromeColors.backgroundHex ?? "nil"
            let currentBorderHex = currentChromeColors.borderHex ?? "nil"
            let currentActiveIndicatorHex = currentChromeColors.activeIndicatorHex ?? "nil"
            let currentThicknessLog = currentThickness.map { String(format: "%.2f", $0) } ?? "nil"
            let nextThicknessLog = nextThicknessPt.map { String(format: "%.2f", $0) } ?? "nil"
            GhosttyApp.shared.logBackground(
                "theme apply workspace=\(id.uuidString) reason=\(reason) m1b=\(useThemeM1bPath) customColor=\(customColor ?? "nil") currentBg=\(currentBackgroundHex) nextBg=\(nextHex) currentBorder=\(currentBorderHex) nextBorder=\(nextBorderHex ?? "nil") currentActiveIndicator=\(currentActiveIndicatorHex) nextActiveIndicator=\(nextActiveIndicatorHex ?? "nil") currentThickness=\(currentThicknessLog) nextThickness=\(nextThicknessLog) noop=\(isNoOp)"
            )
        }

        if isNoOp {
            return
        }

        var nextAppearance = currentAppearance
        nextAppearance.chromeColors.backgroundHex = nextHex
        nextAppearance.chromeColors.borderHex = nextBorderHex
        nextAppearance.chromeColors.activeIndicatorHex = nextActiveIndicatorHex
        nextAppearance.chromeColors.notificationHex = nextStates.notification
        nextAppearance.tabActivityColors = nextActivityColors
        nextAppearance.dividerStyle.thicknessPt = nextThicknessPt
        nextStrip.apply(to: &nextAppearance)
        themeStatePalette = nextStates

        var nextConfiguration = bonsplitController.configuration
        nextConfiguration.appearance = nextAppearance
        bonsplitController.configuration = nextConfiguration
        // Mark recolors are resolved per theme; a light/dark flip or a theme's
        // `[states]` re-resolves them.
        if !activityColorsMatch || !statesMatch {
            syncSurfacePanelActivityStates()
        }

        if GhosttyApp.shared.backgroundLogEnabled {
            GhosttyApp.shared.logBackground(
                "theme applied workspace=\(id.uuidString) reason=\(reason) resultingBg=\(bonsplitController.configuration.appearance.chromeColors.backgroundHex ?? "nil") resultingBorder=\(bonsplitController.configuration.appearance.chromeColors.borderHex ?? "nil") resultingActiveIndicator=\(bonsplitController.configuration.appearance.chromeColors.activeIndicatorHex ?? "nil") resultingThickness=\(bonsplitController.configuration.appearance.dividerStyle.thicknessPt.map { String(format: "%.2f", $0) } ?? "nil")"
            )
        }
    }

    init(
        id: UUID? = nil,
        title: String = "Terminal",
        stableDefaultTitle: String? = nil,
        workingDirectory: String? = nil,
        rootDirectory: String? = nil,
        configTemplate: ghostty_surface_config_s? = nil,
        initialTerminalCommand: String? = nil,
        initialTerminalInput: String? = nil,
        initialTerminalEnvironment: [String: String] = [:],
        initialPanelID: UUID? = nil,
        initialRemoteTarget: HCRemoteTarget? = nil,
        restoringSession: Bool = false
    ) {
        // Tier 1 persistence, Phase 1.5: accept an optional restore-time id so
        // workspace UUIDs can survive across app restarts. Nil mints a fresh
        // UUID (the normal creation path); a supplied id is used as-is (the
        // restore path in `TabManager.restoreSessionSnapshot`).
        let workspaceID = id ?? UUID()
        self.id = workspaceID
        WorkspaceMetadataStore.shared.register(workspaceId: workspaceID)
        EventEmitter.shared.enrollTransientWorkspaceConstruction(workspaceID)
        self.processTitle = title
        let trimmedStableDefaultTitle = stableDefaultTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.stableDefaultTitle = trimmedStableDefaultTitle.isEmpty ? nil : trimmedStableDefaultTitle
        self.title = title
        self.customTitle = nil

        let trimmedWorkingDirectory = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasWorkingDirectory = !trimmedWorkingDirectory.isEmpty
        self.currentDirectory = hasWorkingDirectory
            ? trimmedWorkingDirectory
            : FileManager.default.homeDirectoryForCurrentUser.path
        let normalizedRoot = Self.normalizedRootDirectory(rootDirectory)
        self.rootDirectory = normalizedRoot
        self.rootAdoptionArmed = normalizedRoot == nil

        // Configure bonsplit with keepAllAlive to preserve terminal state
        // and keep split entry instantaneous.
        // Avoid re-reading/parsing Ghostty config on every new workspace; this hot path
        // runs for socket/CLI workspace creation and can cause visible typing lag.
        // At Workspace.init time the custom color is not yet set, so initial bonsplit
        // appearance uses the theme's default context (workspaceColor=nil). The first
        // `applyGhosttyChrome` call — triggered on workspace mount — re-applies with the
        // actual custom color once the Workspace is installed in the sidebar.
        // Model-only logic tests have no NSApplication. Avoid initializing
        // GhosttyApp just to seed Bonsplit's initial appearance in that hostless
        // context; the launched app keeps using Ghostty's real theme values.
        let initialBackgroundColor: NSColor
        let initialBackgroundOpacity: Double
        if NSApp == nil {
            initialBackgroundColor = .windowBackgroundColor
            initialBackgroundOpacity = 1.0
        } else {
            initialBackgroundColor = GhosttyApp.shared.defaultBackgroundColor
            initialBackgroundOpacity = GhosttyApp.shared.defaultBackgroundOpacity
        }
        var appearance = Self.bonsplitAppearance(
            from: initialBackgroundColor,
            backgroundOpacity: initialBackgroundOpacity,
            context: nil,
            tokens: ChromeScaleTokens.resolved(from: .standard)
        )
        // C11-41: tab bar chrome state was removed; always show the full tab bar.
        appearance.showsTabBar = true
        appearance.showTabOrdinals = PanelOrdinalDisplaySettings.showsSurfaceIds()
        appearance.tabLayout = PanelLayoutSettings.bonsplitLayout(PanelLayoutSettings.mode())
        let config = BonsplitConfiguration(
            allowSplits: true,
            allowCloseTabs: true,
            // Keep Bonsplit's X enabled even when this is the only pane —
            // the workspace handler intercepts the request and resets the
            // pane (close all tabs + open a fresh terminal) instead of
            // tearing the workspace down. Bonsplit refuses to actually
            // remove the last pane, which is the right contract.
            allowCloseLastPane: true,
            allowTabReordering: true,
            allowCrossPaneTabMove: true,
            autoCloseEmptyPanes: true,
            contentViewLifecycle: .keepAllAlive,
            newTabPosition: .current,
            // C11-184: leading activity state, trailing always-visible close X,
            // and the two-item right-click menu (Close Tab, Close Pane).
            simplifiedTabContextMenu: true,
            // Hide the Browser / Markdown spawn buttons when the operator has
            // disabled those surface types. `applySurfaceAvailability()` keeps
            // these live as the toggles change.
            showsBrowserSpawnButton: PanelTypeAvailability.isEnabled(.browser),
            showsMarkdownSpawnButton: PanelTypeAvailability.isMarkdownSpawnButtonVisible(),
            appearance: appearance
        )
        self.bonsplitController = BonsplitController(configuration: config)
        bonsplitController.contextMenuShortcuts = Self.buildContextMenuShortcuts()
        bonsplitController.tabColorPalette = Self.bonsplitTabColorPalette()

        // Subscribe to UserDefaults.standard.chromeScalePreset so chrome scale
        // changes from any writer (Settings UI, `defaults write`, future
        // migrations) propagate to this Workspace's Bonsplit configuration.
        // The observer is constructed AFTER bonsplitController so its callback
        // can safely read/write `bonsplitController.configuration`. (C11-6)
        self.chromeScaleObserver = ChromeScaleObserver { [weak self] in
            self?.applyChromeScale(reason: "userdefaults-change")
        }

        // Mirror the chrome-scale observer: react to surface-availability
        // toggles so the Browser / Markdown spawn buttons appear/disappear
        // live, without an app restart.
        self.panelAvailabilityObserver = PanelAvailabilityObserver { [weak self] in
            self?.applySurfaceAvailability()
        }

        // React to the "Show surface IDs in tab titles" toggle live.
        self.panelOrdinalDisplayObserver = PanelOrdinalDisplayObserver { [weak self] in
            self?.applyPanelOrdinalDisplay()
        }

        // Remember a toggled rail: the fingerprint sees the new set, so the
        // autosave pass this asks for writes it.
        bonsplitController.onRailToggled = { _, _ in
            AppDelegate.shared?.requestSessionAutosave(source: "rail.toggle")
        }

        // React to the Tab layout setting (Tabs | Rail) live.
        self.panelLayoutObserver = PanelLayoutObserver { [weak self] in
            self?.applyPanelLayout()
        }
        // The same setting, switched from an area's tab sheet or rail.
        bonsplitController.tabLayoutSwitch = PanelLayoutSettings.layoutSwitch { [weak self] in
            self?.applyPanelLayout()
        }

        // The rail tip reads overflow, the count-cell anchor, and the sheet.
        // Any area can record an overflow day; only the front one shows the tip.
        bonsplitController.onTabStripOverflow = { [weak self] paneId, overflowing in
            guard let self else { return }
            PanelRailTipCenter.shared.noteOverflow(workspace: self, paneId: paneId, overflowing: overflowing)
        }
        bonsplitController.onCountCellAnchor = { [weak self] paneId, view in
            guard let self else { return }
            PanelRailTipCenter.shared.noteAnchor(workspace: self, paneId: paneId, view: view)
        }
        bonsplitController.onTabSheetOpenChanged = { [weak self] paneId, open in
            guard let self else { return }
            PanelRailTipCenter.shared.noteSheet(workspace: self, paneId: paneId, open: open)
        }
        bonsplitController.onCountCellTapped = { [weak self] paneId in
            guard let self else { return false }
            return PanelRailTipCenter.shared.performShowListFromCountCell(workspace: self, paneId: paneId)
        }

        // Remove the default "Welcome" tab that bonsplit creates
        let welcomeBonsplitTabIds = bonsplitController.allTabIds

        var initialBonsplitTabId: TabID?
        // Restore supplies every panel itself. Constructing a fresh placeholder
        // here could start a second hc terminal before the saved IDs are applied.
        if !restoringSession {
            // C11H-363: a recovered terminal on a linked machine keeps its
            // machine; a local path never becomes its working directory.
            let terminalPanel = TerminalPanel(
                id: initialPanelID,
                workspaceId: self.id,
                context: GHOSTTY_SURFACE_CONTEXT_TAB,
                configTemplate: configTemplate,
                workingDirectory: hasWorkingDirectory && initialRemoteTarget == nil ? trimmedWorkingDirectory : nil,
                initialCommand: initialTerminalCommand,
                initialInput: initialTerminalInput,
                initialEnvironmentOverrides: initialTerminalEnvironment,
                remoteTarget: initialRemoteTarget
            )
            panels[terminalPanel.id] = terminalPanel
            // Initialization bypasses panels.didSet. Register the first tab through
            // the same identity-only seam used by later inserts and restored tabs.
            JournalCoordinator.shared.register(panelID: terminalPanel.id, workspaceID: self.id)
            panelTitles[terminalPanel.id] = terminalPanel.displayTitle
            seedTerminalInheritanceFontPoints(panelId: terminalPanel.id, configTemplate: configTemplate)
            followHCRemoteStatus(terminalPanel)

            // Create initial tab in bonsplit and store the mapping
            if let bonsplitTabId = bonsplitController.createTab(
                title: TitleFormatting.sidebarLabel(from: title),
                icon: "terminal.fill",
                kind: PanelKind.terminal,
                isDirty: false,
                isPinned: false,
                displayOrdinal: TerminalController.shared.surfaceOrdinal(forSurfaceUUID: terminalPanel.id)
            ) {
                bonsplitTabIdToTabId[bonsplitTabId] = terminalPanel.id
                initialBonsplitTabId = bonsplitTabId
            }
        }

        // Close the default Welcome tab(s)
        for welcomeBonsplitTabId in welcomeBonsplitTabIds {
            bonsplitController.closeTab(welcomeBonsplitTabId)
        }

        bonsplitController.onExternalTabDrop = { [weak self] request in
            self?.handleExternalTabDrop(request) ?? false
        }
        bonsplitController.onTabSelectedByUser = { [weak self] bonsplitTabId, _ in
            self?.noteOperatorTabSelection(bonsplitTabId: bonsplitTabId)
        }
        bonsplitController.onTabCloseRequest = { [weak self] bonsplitTabId, _ in
            self?.markExplicitClose(bonsplitTabId: bonsplitTabId)
        }
        bonsplitController.surfaceRefProvider = { [weak self] bonsplitTabId in
            guard let self, let panelId = self.tabIdFromBonsplitTabId(bonsplitTabId) else { return nil }
            return TerminalController.shared.surfaceRefOnly(forSurfaceUUID: panelId)
        }
        bonsplitController.copyLinkAvailabilityProvider = { [weak self] bonsplitTabId in
            self?.panel(for: bonsplitTabId) != nil
        }
        installPanelSheetDetailProviders()

        // Set ourselves as delegate
        bonsplitController.delegate = self
        // The initial root area predates delegate installation. Later areas
        // are registered by didSplitPane, including session/blueprint restore.
        for paneId in bonsplitController.allPaneIds {
            _ = TerminalController.shared.v2EnsureHandleRef(kind: .pane, uuid: paneId.id)
        }

        // Ensure bonsplit has a focused pane and our didSelectTab handler runs for the
        // initial terminal. bonsplit's createTab selects internally but does not emit
        // didSelectTab, and focusedPaneId can otherwise be nil until user interaction.
        if let initialBonsplitTabId {
            // Focus the pane containing the initial tab (or the first pane as fallback).
            let paneToFocus: PaneID? = {
                for paneId in bonsplitController.allPaneIds {
                    if bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == initialBonsplitTabId }) {
                        return paneId
                    }
                }
                return bonsplitController.allPaneIds.first
            }()
            if let paneToFocus {
                bonsplitController.focusPane(paneToFocus)
            }
            bonsplitController.selectTab(initialBonsplitTabId)
        }

        // C11-134: breadcrumb this workspace's surface shape (per-type panel
        // counts) whenever it changes, so Sentry hang reports can answer "how
        // many browser surfaces were open?". Counts only — never titles or
        // URLs. removeDuplicates keeps it to genuine state changes; debounce
        // coalesces bulk transitions like session restore.
        surfaceShapeBreadcrumbCancellable = $panels
            .map { panels -> PanelShapeCounts in
                var counts = PanelShapeCounts()
                for panel in panels.values {
                    switch panel.panelType {
                    case .terminal: counts.terminals += 1
                    case .browser: counts.browsers += 1
                    case .markdown: counts.markdown += 1
                    }
                }
                return counts
            }
            .removeDuplicates()
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] counts in
                guard let self else { return }
                sentryBreadcrumb("surface.shape", category: "shape", data: [
                    "workspace": String(self.id.uuidString.prefix(8)),
                    "terminals": counts.terminals,
                    "browsers": counts.browsers,
                    "markdown": counts.markdown,
                ])
            }

        // C11-163: emit surface.created / surface.closed by diffing $panels.
        // Subscribing fires once synchronously with the current set (the seed
        // terminal), then on every subsequent mutation — a single chokepoint
        // that no create/close/reattach/teardown path can bypass. No debounce:
        // events must be observable within 1s (EVT-6).
        workspaceCreationPendingRestore = restoringSession
        if !restoringSession {
            EventEmitter.shared.emitWorkspaceCreated(workspace: self.id, title: self.title, rootDirectory: self.rootDirectory)
        }
        panelEventsCancellable = $panels
            .sink { [weak self] newPanels in
                self?.reconcilePanelEvents(newPanels)
            }
        workspaceMetadataObserver = NotificationCenter.default.publisher(for: WorkspaceMetadataStore.didChangeNotification)
            .sink { [weak self] notification in
                guard let self, notification.userInfo?["workspaceId"] as? UUID == self.id else { return }
                self.refreshMetadataProjection()
            }
        refreshMetadataProjection()
        refreshMissionObservation()
    }

    deinit {
        activeRemoteSessionControllerID = nil
        remoteSessionController?.stop()
        mailboxDispatcher?.stop()
        // CMUX-10: invalidate any in-flight persistent-flash timers so the
        // run loop drops its retain on them. Direct invalidate here rather
        // than `cancelAllPersistentFlashes()` — the panel/pane/teardown paths
        // already remove surface metadata, and routing through the metadata
        // store during deallocation is unnecessary noise. `Workspace` is
        // `@MainActor` so the last release must run on main; `assumeIsolated`
        // lets the iso-checker see that.
        MainActor.assumeIsolated {
            emitWorkspaceTeardownEvents()
            for state in persistentFlashPanels.values {
                state.timer.invalidate()
            }
            persistentFlashPanels.removeAll()
        }
    }

    /// C11-163: diff the panel set against the last-known ids and publish
    /// surface lifecycle events. Runs synchronously inside `$panels` delivery
    /// (main actor); `EventEmitter.emit` is fire-and-forget so this never
    /// blocks. A rolled-back create surfaces as a balanced created→closed pair;
    /// a cross-pane detach→reattach as closed→created (amendment D move policy).
    private func reconcilePanelEvents(_ newPanels: [UUID: any Panel]) {
        guard !didEmitWorkspaceClose else { return }
        let newIds = Set(newPanels.keys)
        guard newIds != lastKnownPanelIds else { return }
        for createdId in newIds.subtracting(lastKnownPanelIds) {
            guard let panel = newPanels[createdId] else { continue }
            if let terminal = panel as? TerminalPanel { observePersistentRecovery(terminal) }
            // This callback runs in @Published.willSet. Register the supplied
            // new tab directly; self.panels still contains the old collection.
            _ = TerminalController.shared.v2EnsureHandleRef(kind: .surface, uuid: createdId)
            let lineage = PanelLineage.shared.panelInserted(panel, in: self)
            EventEmitter.shared.emitPanelCreated(
                workspace: id,
                panel: createdId,
                kind: panel.panelType.rawValue,
                title: panel.displayTitle,
                parentPanelId: lineage?.parentPanelId,
                origin: lineage?.origin ?? .unknown,
                originDetail: lineage?.originDetail
            )
        }
        for closedId in lastKnownPanelIds.subtracting(newIds) {
            hcResumeSubscriptions.removeValue(forKey: closedId)
            hcRecoveryTasks.removeValue(forKey: closedId)?.cancel()
            // A move closes here and creates in the other workspace: only a
            // panel gone from every workspace leaves the queue and the strip.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard HCRestoreProgress.shared.locate(closedId) == nil else { return }
                    HCHostEndResumeQueue.shared.cancel(panelID: closedId)
                    LaunchResumeGate.shared.forget(closedId)
                    HCRestoreProgress.shared.remove(panelID: closedId)
                }
            }
            EventEmitter.shared.emitSurfaceClosed(workspace: id, surface: closedId)
        }
        lastKnownPanelIds = newIds
    }

    /// The workspace is closed for good: stop its dispatcher and remove its
    /// mailbox folder if no file is in it (C11H-439). A workspace that opens
    /// again under the same id makes a new one.
    func retireMailboxForGood() {
        guard let dispatcher = mailboxDispatcher else { return }
        mailboxDispatcher = nil
        dispatcher.retire()
    }

    /// Creates a per-workspace mailbox dispatcher bound to this workspace's
    /// UUID and starts watching `$C11_STATE/workspaces/<id>/mailboxes/_outbox/`.
    /// Idempotent. A no-op `silent` handler is registered so topic-silent
    /// flows work before Step 10 lands the real stdin handler.
    ///
    /// The `stdin` handler writes via `TextBoxSubmit.send(_:via:)` rather
    /// than raw `sendText`. Ghostty wraps `sendText` bytes in bracketed-paste
    /// markers (`ESC[200~…ESC[201~`), and bracketed paste is specifically
    /// designed so embedded `\n`/`\r` do NOT auto-execute — line discipline
    /// (zsh ZLE, bash readline) and TUI raw-mode input handlers only submit
    /// when a real Return arrives outside the paste. So `sendText` alone
    /// leaves the framed `<c11-msg>` block sitting in the recipient's
    /// input buffer without ever reaching the agent. `TextBoxSubmit.send`
    /// bracketed-pastes the content and then dispatches a synthetic Return
    /// key (with the 200 ms gap Claude CLI's paste-processing requires),
    /// which submits the multi-line block as one user turn for TUI
    /// recipients (Claude Code, codex) and as a (failing) command for
    /// cooked-mode shells — the latter being undefined behavior anyway,
    /// since `mailbox.delivery=stdin` only makes sense on agent surfaces.
    func startMailboxDispatcher() {
        guard mailboxDispatcher == nil else { return }
        let stateURL: URL
        do {
            stateURL = try MailboxLayout.defaultStateURL()
        } catch {
            return
        }
        let resolver = MailboxPanelResolver(workspaceId: self.id, canonicalOwner: { panelID in
            guard let owner = ConversationStorePanelRefCache.shared.mailboxOwner(surfaceId: panelID),
                  let workspaceID = JournalCoordinator.shared.target(panelID: owner.panelID) else { return nil }
            return (owner.panelID, workspaceID)
        }, panelFacts: { [weak self] in
            // C11H-360: which of this workspace's panels run on a linked machine.
            // C11H-445: and the kind detection sees in each, so the delivery
            // default follows the live agent (a shell once it exits, a remote
            // agent hc names). One main read per dispatch.
            let read: () -> [UUID: MailboxPanelResolver.PanelFacts] = {
                MainActor.assumeIsolated {
                    guard let self else { return [:] }
                    var facts: [UUID: MailboxPanelResolver.PanelFacts] = [:]
                    for (id, panel) in self.panels {
                        if let machine = (panel as? TerminalPanel)?.hcRemoteTarget?.machine {
                            facts[id, default: .init()].linkedMachine = machine
                        }
                    }
                    for (id, kind) in self.detectedTerminalTypesByPanel where self.panels[id] != nil {
                        facts[id, default: .init()].detectedKind = kind
                    }
                    return facts
                }
            }
            if Thread.isMainThread { return read() }
            var result: [UUID: MailboxPanelResolver.PanelFacts] = [:]
            DispatchQueue.main.sync { result = read() }
            return result
        }, detectedKindAnywhere: { panelID in
            // C11H-445: a shared OpenCode owner's detected kind, wherever it
            // is, so an alias and a direct send pick the same delivery.
            let read: () -> String? = {
                MainActor.assumeIsolated {
                    AppDelegate.shared?.workspaceContainingPanel(panelId: panelID)?.workspace
                        .detectedTerminalTypesByPanel[panelID]
                }
            }
            if Thread.isMainThread { return read() }
            var result: String?
            DispatchQueue.main.sync { result = read() }
            return result
        }, localAnswersAnywhere: { address in
            // C11H-360: asked only when every match here is a linked panel.
            let read: () -> Bool = {
                MainActor.assumeIsolated {
                    let surfaces = AppDelegate.shared?.mailboxAddressableSurfaces() ?? []
                    return MailboxMatcher.localAnswers(address, from: surfaces, identity: { $0.identity })
                }
            }
            if Thread.isMainThread { return read() }
            var result = false
            DispatchQueue.main.sync { result = read() }
            return result
        }) { [weak self] in
            guard let self else { return [] }
            // `panels` is @Published. Read it from main to avoid the SwiftUI/Combine
            // non-main warning under Swift 5.10+; dispatch volume is low enough
            // that the bounded hop is invisible.
            if Thread.isMainThread {
                return Array(self.panels.keys)
            }
            var result: [UUID] = []
            DispatchQueue.main.sync { result = Array(self.panels.keys) }
            return result
        }
        let dispatcher = MailboxDispatcher(
            workspaceId: self.id,
            stateURL: stateURL,
            resolver: resolver
        )
        dispatcher.registerHandler(name: "silent") { _, _, _ in
            .init(outcome: .ok)
        }
        let stdinHandler = StdinMailboxHandler { [weak self] surfaceId, envelopeId, recipientName, text in
            guard let self else { return .surfaceNotFound }
            // Canonical OpenCode mail may have arrived through an alias in
            // another workspace. The handler is already on the main actor.
            let target = self.panels[surfaceId] != nil ? self
                : AppDelegate.shared?.workspaceContainingPanel(panelId: surfaceId)?.workspace
            guard let target else { return .surfaceNotFound }
            return target.deliverOrBufferMailboxStdin(
                surfaceId: surfaceId,
                envelopeId: envelopeId,
                recipientName: recipientName,
                block: text
            )
        }
        dispatcher.registerHandler(
            name: "stdin",
            stdinHandler.asDispatcherFunction()
        )
        dispatcher.start()
        mailboxDispatcher = dispatcher
    }

    /// Ring or buffer. The typed text is the one doorbell line, never a
    /// `<c11-msg>` block. Runs on the main actor (the handler's writer hop)
    /// and does no file I/O: the ring checks the inbox off-main and does not
    /// claim it. The dispatcher has already copied the envelope into the
    /// recipient's filesystem inbox, so `c11 mailbox recv` and the hook drain
    /// still find it.
    func deliverOrBufferMailboxStdin(
        surfaceId: UUID,
        envelopeId: String,
        recipientName: String,
        block: String
    ) -> StdinMailboxHandler.WriteOutcome {
        guard let panel = panels[surfaceId] else {
            mailboxDispatcher?.logStdinLifecycle(id: envelopeId, recipient: recipientName,
                outcome: .doorbellSkipped, reason: "target_gone", recipientPanel: surfaceId)
            return .surfaceNotFound
        }
        guard let terminalPanel = panel as? TerminalPanel else {
            mailboxDispatcher?.logStdinLifecycle(id: envelopeId, recipient: recipientName,
                outcome: .doorbellSkipped, reason: "not_terminal", recipientPanel: surfaceId)
            return .surfaceNotTerminal
        }

        // C11H-445: the panel's inbox rescan may have queued this envelope
        // already (a dispatch's post-copy recheck racing it); queue it once.
        if mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId).contains(where: { $0.id == envelopeId }) {
            return .buffered(bytes: block.utf8.count)
        }

        if let reason = mailboxDoorbellUnavailableReason(surfaceId: surfaceId) {
            mailboxDispatcher?.logStdinLifecycle(id: envelopeId, recipient: recipientName,
                outcome: .doorbellSkipped, reason: reason)
        }

        let entry = MailboxStdinBuffer.Entry(
            id: envelopeId,
            recipientName: recipientName,
            block: block,
            bufferedAt: Date(),
            inboxWorkspaceId: id,
            recipientPanelId: surfaceId
        )
        let captureNote = MailboxDoorbellCaptureNote()
        var ringEpoch = "none"
        var lastInput: MailboxDoorbell.Input?
        let gate = mailboxDeliveryGate(surfaceId: surfaceId, terminalPanel: terminalPanel, arrivingID: envelopeId)
        let admitted = MailboxStdinDelivery.deliver(
            state: mailboxStdinState,
            surfaceId: surfaceId,
            entry: entry,
            gate: gate,
            logEvicted: { [weak self] evicted in
                self?.mailboxDispatcher?.logStdinLifecycle(
                    id: evicted.id,
                    recipient: evicted.recipientName,
                    outcome: .evicted,
                    recipientPanel: evicted.recipientPanelId
                )
            },
            ringInput: { [weak self] capturePrompt in
                guard let self else { return .absent }
                let input = self.mailboxDoorbellInput(
                    surfaceId: surfaceId,
                    terminalPanel: terminalPanel,
                    capturePrompt: capturePrompt
                )
                ringEpoch = input.epoch
                lastInput = input
                if capturePrompt {
                    captureNote.failed = input.prompt == nil
                    captureNote.stranded = input.prompt == .draft
                        && self.mailboxDoorbellComposerIsInvitation(terminalPanel: terminalPanel)
                }
                return input
            },
            noteRing: { [weak self] decision, effect in
                guard let self else { return }
                // C11-748: c11's own line is being looked at in this idle period (stranded, or written and not
                // drawn yet). New mail holds once-per-idle like any other, but its plan would replace that
                // look with the 5-minute re-ring. The line is looked at now instead, and that look plans.
                if decision == .skip(reason: "once_per_idle"), let last = lastInput,
                   MailboxDoorbellSequence.isStrandedLook(last) {
                    self.logMailboxDoorbell(surfaceId: surfaceId, entry: entry, effect: effect)
                    // A look already due that soon stands: a stream of mail must not keep pushing it back.
                    if !self.mailboxDoorbellLookIsDue(surfaceId: surfaceId, within: MailboxDoorbellSequence.shortRecheck) {
                        self.scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: MailboxDoorbellSequence.shortRecheck)
                    }
                    return
                }
                let retryBusy = captureNote.failed && decision == .skip(reason: "unavailable")
                let strandedDoorbell: Bool
                if case .keep(let reason) = effect {
                    strandedDoorbell = reason == "draft" && captureNote.stranded
                } else {
                    strandedDoorbell = false
                }
                let plan = self.mailboxDoorbellPlan(
                    decision: decision,
                    surfaceId: surfaceId,
                    epoch: ringEpoch,
                    busyExhausted: false,
                    strandedDoorbell: strandedDoorbell
                )
                if !retryBusy {
                    if strandedDoorbell, case .keep(let reason) = effect {
                        self.logMailboxDoorbellEntriesOnce(
                            surfaceId: surfaceId,
                            entries: [entry],
                            outcome: .doorbellSkipped,
                            reason: MailboxHoldNotice.loggedSkipReason(
                                decisionReason: reason,
                                relook: plan.relook
                            )
                        )
                    } else {
                        self.logMailboxDoorbell(surfaceId: surfaceId, entry: entry, effect: effect)
                    }
                }
                guard case .keep = effect else { return }
                if retryBusy {
                    self.scheduleMailboxDoorbellRecheck(
                        surfaceId: surfaceId,
                        after: MailboxDoorbellSequence.busyRetryGap,
                        busyTry: 1
                    )
                    return
                }
                // Oldest first, as every later look names it.
                self.logMailboxDoorbellRelook(
                    self.mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId),
                    plan: plan,
                    surfaceId: surfaceId
                )
                self.scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
            },
            noteHeldUntil: { [weak self] deadline in
                self?.scheduleMailboxDoorbellDecayRecheck(surfaceId: surfaceId, deadline: deadline)
            },
            noteInputTransactionHeld: { [weak self] in
                self?.scheduleMailboxDoorbellRecheck(
                    surfaceId: surfaceId,
                    after: MailboxDoorbellSequence.shortRecheck
                )
            }
        )
        switch admitted {
        case .ok(let bytes):
            return .ok(bytes: bytes)
        case .buffered(let bytes):
            return .buffered(bytes: bytes)
        case .doorbell(let bytes, let effect):
            performMailboxDoorbell(
                surfaceId: surfaceId,
                terminalPanel: terminalPanel,
                effect: effect
            )
            return .buffered(bytes: bytes)
        }
    }

    /// Journal and attention for one ring decision. `capturePrompt` reads the
    /// screen only when the caller already knows the other checks would ring.
    private func mailboxDoorbellInput(
        surfaceId: UUID,
        terminalPanel: TerminalPanel,
        capturePrompt: Bool
    ) -> MailboxDoorbell.Input {
        let attention = PanelMetadataStore.shared.attentionSnapshot(
            workspaceId: id,
            surfaceId: surfaceId
        )
        let ledger = mailboxStdinState.doorbell.ledger(for: surfaceId)
        let now = Date()
        let journalSnapshot = mailboxJournalSnapshot(surfaceId)
        let epoch = mailboxStdinState.buffer.ringEpoch(surfaceId: surfaceId)
        let prompt: PromptInputState?
        let nativeRoute = registeredNativeMailbox(surfaceId: surfaceId) != nil
        let headless = mailboxDoorbellIsHeadless(terminalPanel)
        var headlessHold: String?
        var idleScreen: MailboxIdleScreen.Verdict?
        if capturePrompt && !nativeRoute {
            if headless {
                // C11H-306: nil while the composer read is under way. The caller then takes the busy-read path
                // (no row), and the read's completion looks again.
                let read = mailboxHeadlessRead(terminalPanel)
                prompt = read?.prompt
                headlessHold = read?.hold
            } else if let captured = mailboxDoorbellCapture(terminalPanel: terminalPanel) {
                prompt = captured.state
                idleScreen = captured.idleScreen
            } else {
                prompt = nil
            }
        } else {
            prompt = nil
        }
        var input = MailboxDoorbellSequence.namingUnread(
            MailboxDoorbell.Input(
                hasUnread: mailboxStdinState.buffer.pendingCount(surfaceId: surfaceId) > 0,
                stdinDelivery: mailboxDeliveryIncludesStdin(surfaceId: surfaceId),
                optedOut: mailboxDoorbellOptedOut(surfaceId: surfaceId),
                inFlight: ledger.inFlight,
                nativeRoute: nativeRoute,
                suppressed: attention.suppressed,
                rungThisEpoch: ledger.rung(in: epoch),
                turnlessReringDue: MailboxDoorbellSequence.turnlessReringDue(
                    at: mailboxTurnlessReringAt(surfaceId: surfaceId, epoch: epoch),
                    now: now
                ),
                recentAttempts: ledger.rings(at: now),
                focused: focusedPanelId == surfaceId,
                operatorKeyAge: MailboxDoorbellSequence.operatorKeyAge(
                    keyAt: terminalPanel.surface.lastOperatorKeyAt,
                    inputAt: terminalPanel.surface.lastOperatorInputAt,
                    now: now
                ),
                textBoxUnsent: MailboxDoorbellSequence.textBoxHoldsUnsent(terminalPanel.textBoxContent),
                prompt: prompt,
                journalInterruptionSettling: MailboxStdinDelivery.journalInterruptionSettling(
                    journalSnapshot,
                    now: now
                ),
                epoch: epoch,
                now: now
            ),
            entries: mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId),
            coveredIds: ledger.coveredIds
        )
        input.strandedPending = ledger.strandedPending
        // C11-710: a paused panel is the hold, before any screen is read.
        input.inputPaused = terminalPanel.surface.hcSession?.disconnectedInput?.isFaulted == true
        input.withheldLine = ledger.withheldLine
        input.strandedReturns = ledger.strandedReturnsNotTaken
        input.clearUnconfirmed = ledger.clearUnconfirmed
        input.sinceRing = ledger.rung(in: epoch) ? ledger.rungAt.map { now.timeIntervalSince($0) } : nil
        input.headless = headless
        input.headlessHold = headlessHold
        input.headlessStranded = headless && ledger.headlessStrandedEpoch == epoch
        // C11-712: with the turn unknown, only a screen read as idle is rung.
        input.turnUnknown = !nativeRoute && mailboxTurnIsUnknown(surfaceId: surfaceId, terminalPanel: terminalPanel,
                                                                 headless: headless)
        input.idleScreen = idleScreen
        // C11-751: a dialog the journal holds open is the hold, before any screen is read.
        input.journalAsk = MailboxStdinDelivery.journalAskOpen(journalSnapshot)
        return input
    }

    /// C11H-304: an hc terminal running with no screen (a hidden workspace's panel restored headless after a
    /// relaunch, or one started behind a locked screen). The typed doorbell reads hc's status and hc's paint of the
    /// screen instead (C11H-306).
    private func mailboxDoorbellIsHeadless(_ terminalPanel: TerminalPanel) -> Bool {
        if let seam = mailboxIsHeadlessForTesting { return seam(terminalPanel.id) }
        let surface = terminalPanel.surface
        return surface.surface == nil && surface.hcHeadlessBridge != nil && surface.usesPersistentHCInput
    }

    private func mailboxHeadlessRecord(_ terminalPanel: TerminalPanel) -> HCTerminalRecord? {
        if let seam = mailboxHeadlessRecordForTesting { return seam(terminalPanel.id) }
        return terminalPanel.surface.hcLiveRecord
    }

    /// C11H-304, C11H-306: the prompt read for a panel with no screen. hc's status says whether the agent is at
    /// its prompt (only a record from a reachable core counts); at its prompt, a read of hc's paint of the screen
    /// says what its composer holds, classified as the screen path classifies its own capture. Nil while that read
    /// is under way: this starts it, and its completion looks again (`startMailboxHeadlessComposerRead`).
    private func mailboxHeadlessRead(_ terminalPanel: TerminalPanel) -> MailboxHeadlessPrompt.Read? {
        let record = mailboxHeadlessRecord(terminalPanel)
        let reachable = record.map { $0.machineAvailability == .local || $0.machineAvailability == .connected } ?? false
        let readiness = reachable ? HCHeadless.promptReadiness(record) : .waiting
        let fresh = mailboxFreshHeadlessComposerRead(terminalPanel.id, record: record)
        if let read = MailboxHeadlessPrompt.read(readiness: readiness, composer: fresh?.observation) { return read }
        startMailboxHeadlessComposerRead(terminalPanel)
        return nil
    }

    /// A read taken against the hc record the panel still has, within `MailboxHeadlessComposerRead.freshnessNanoseconds`.
    /// It only steers the decision; the ring reads again before its text and before its Return.
    private func mailboxFreshHeadlessComposerRead(_ surfaceId: UUID, record: HCTerminalRecord?) -> MailboxHeadlessComposerRead? {
        guard let read = mailboxHeadlessComposerReads[surfaceId], read.isFresh, read.matches(record) else { return nil }
        return read
    }

    /// One read for the panel unless one is under way; when it lands, the buffered ring looks again.
    private func startMailboxHeadlessComposerRead(_ terminalPanel: TerminalPanel) {
        let surfaceId = terminalPanel.id
        guard !mailboxHeadlessComposerReadsInFlight.contains(surfaceId) else { return }
        mailboxHeadlessComposerReadsInFlight.insert(surfaceId)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.readMailboxHeadlessComposer(surfaceId: surfaceId)
            self.mailboxHeadlessComposerReadsInFlight.remove(surfaceId)
            self.ringMailboxDoorbellIfStillBuffered(surfaceId: surfaceId)
        }
    }

    /// C11H-306: a panel that had no screen got one (`TerminalSurface.handOffHeadlessHC`). Its last headless read no
    /// longer counts, and held mail looks again once the first paint has had a moment to reach the screen; nothing
    /// else would look before the held series' next step.
    func mailboxPanelGotScreen(surfaceId: UUID) {
        mailboxHeadlessComposerReads.removeValue(forKey: surfaceId)
        guard mailboxStdinState.buffer.pendingCount(surfaceId: surfaceId) > 0 else { return }
        scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: MailboxDoorbellSequence.shortRecheck)
    }

    /// C11H-306: one read of a headless panel's composer, now: hc's paint through a watch-only attach, replayed and
    /// classified off the main thread. The panel lookups and the remembered result stay on main. Nil when the
    /// panel is gone.
    @MainActor
    func readMailboxHeadlessComposer(surfaceId: UUID) async -> HCComposerObservation? {
        guard let panel = panels[surfaceId] as? TerminalPanel else { return nil }
        let record = mailboxHeadlessRecord(panel)
        let harness = surfaceActivityTerminalKind(panelId: surfaceId)
        #if DEBUG
        let started = DispatchTime.now().uptimeNanoseconds
        #endif
        let observation: HCComposerObservation
        if let seam = mailboxHeadlessPaintForTesting {
            observation = await HCHeadlessComposer.classify(seam(surfaceId), harness: harness)
        } else if let session = panel.surface.hcSession?.session, let key = record?.key {
            observation = await HCHeadlessComposer.read(session: session, key: key, harness: harness)
        } else {
            observation = .failed(.unavailable)
        }
        guard (panels[surfaceId] as? TerminalPanel) === panel else { return nil }
        mailboxHeadlessComposerReads[surfaceId] = MailboxHeadlessComposerRead(observation: observation, record: record)
        #if DEBUG
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        dlog("mailbox.headless.read panel=\(surfaceId.uuidString.prefix(8)) state=\(observation.state.rawValue) " +
             "why=\(observation.why ?? "-") ms=\(String(format: "%.1f", elapsedMs))")
        #endif
        return observation
    }

    /// C11-724: the composer check for a `c11 send` to an agent in a panel with no screen: hc's paint of the
    /// composer, read as the doorbell reads it, up to `HCHeadless.sendComposerReads` times inside
    /// `sendComposerBudgetSeconds`. Where it cannot be read, the turn state and whether anyone has had a screen
    /// to type in decide (`HCHeadless.sendComposerDecision`). Nothing is written here.
    @MainActor
    func headlessSendComposerDecision(surfaceId: UUID) async -> HCHeadless.ComposerSendDecision {
        let deadline = Date().addingTimeInterval(HCHeadless.sendComposerBudgetSeconds)
        var reads = 0
        var decision = HCHeadless.ComposerSendDecision.readAgain
        while decision == .readAgain, !Task.isCancelled {
            if reads > 0 { try? await Task.sleep(nanoseconds: HCHeadless.sendComposerReadGapNanoseconds) }
            let read = await readMailboxHeadlessComposer(surfaceId: surfaceId)
            reads += 1
            guard let panel = panels[surfaceId] as? TerminalPanel else { return .refuse(reason: "composer_unread") }
            let journal = mailboxJournalSnapshot(surfaceId).flatMap { $0.isHistorical ? nil : $0 }
            decision = HCHeadless.sendComposerDecision(read: read,
                readsLeft: reads < HCHeadless.sendComposerReads && Date() < deadline,
                turnIdle: HCHeadless.sendTurnIdle(journalPhase: journal?.phase,
                                                  hcStatus: mailboxHeadlessRecord(panel)?.status),
                launchedUnseen: panel.surface.hcLaunchedUnseen)
        }
        return decision
    }

    private struct MailboxDoorbellScreen {
        var state: PromptInputState
        var composer: String?
        /// C11-712: whether the rows this read took show a live turn.
        var idleScreen: MailboxIdleScreen.Verdict
    }

    /// One prompt read. Nil when the surface is gone or the renderer is busy.
    private func mailboxDoorbellCapture(terminalPanel: TerminalPanel) -> MailboxDoorbellScreen? {
        if let screen = mailboxDoorbellScreenForTesting {
            let idle = mailboxDoorbellIdleScreenForTesting.map { $0(terminalPanel.id) ?? .unread } ?? .idle
            return screen(terminalPanel.id).map {
                MailboxDoorbellScreen(state: $0, composer: $0 == .draft ? mailboxDoorbellComposerForTesting?(terminalPanel.id) : nil,
                                      idleScreen: idle)
            }
        }
        let harness = surfaceActivityTerminalKind(panelId: terminalPanel.id)
        guard let native = terminalPanel.surface.surface,
              let region = TerminalController.shared.capturePromptInputRegion(surface: native, harness: harness) else {
            return nil
        }
        let state = PromptInputObservation.activeScreen(region, harness: harness).classification.state
        let composer = state == .draft ? PromptInputClassifier.composerText(region, harness: harness) : nil
        // The second, taller read is taken only where its answer is used.
        let near = MailboxIdleScreen.verdict(region: region, harness: harness)
        let unknown = near == .idle
            && mailboxTurnIsUnknown(surfaceId: terminalPanel.id, terminalPanel: terminalPanel, headless: false)
        return MailboxDoorbellScreen(state: state, composer: composer,
            idleScreen: unknown ? mailboxIdleScreenVerdict(region: region, harness: harness, native: native) : near)
    }

    /// C11-712: whether this read shows the agent idle. The rows around the composer first; when they show no
    /// live turn, the foot of the whole screen (`MailboxIdleScreen.verdict(near:screen:)`).
    private func mailboxIdleScreenVerdict(region: PromptRegionSnapshot, harness: String?,
                                          native: ghostty_surface_t) -> MailboxIdleScreen.Verdict {
        let near = MailboxIdleScreen.verdict(region: region, harness: harness)
        guard near == .idle else { return near }
        return MailboxIdleScreen.verdict(near: near, screen: mailboxActiveScreenLines(native))
    }

    /// The rows of the screen as it stands, top to bottom. Nil when the read lost the terminal's lock.
    private func mailboxActiveScreenLines(_ native: ghostty_surface_t) -> [String]? {
        guard case .success(let bytes) = TerminalController.shared.captureTerminalReadBytes(
            surface: native, includeScrollback: false, isAbandoned: { false }, regions: [GHOSTTY_POINT_ACTIVE]),
              let active = bytes.active else { return nil }
        return String(decoding: active, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    /// C11-712: nothing reports where this panel's agent is in its turn. A panel with no screen is rung only on
    /// hc's own word that its agent is idle (`mailboxHeadlessRead`), which is a report, so it is never unknown here.
    private func mailboxTurnIsUnknown(surfaceId: UUID, terminalPanel: TerminalPanel, headless: Bool) -> Bool {
        guard !headless else { return false }
        let gate = mailboxDeliveryGate(surfaceId: surfaceId, terminalPanel: terminalPanel)
        return mailboxPromptGate(surfaceId: surfaceId, gate: gate) == .unknown
    }

    private func mailboxDoorbellComposerIsInvitation(terminalPanel: TerminalPanel) -> Bool {
        let composer: String?
        if mailboxDoorbellIsHeadless(terminalPanel) {
            // C11H-306: the read the decision just used, never a new one.
            let fresh = mailboxFreshHeadlessComposerRead(terminalPanel.id, record: mailboxHeadlessRecord(terminalPanel))
            guard let observation = fresh?.observation, observation.state == .draft else { return false }
            composer = observation.composer
        } else {
            guard let captured = mailboxDoorbellCapture(terminalPanel: terminalPanel), captured.state == .draft else {
                return false
            }
            composer = captured.composer
        }
        guard let composer else { return false }
        let compared = FeedAnswerComposerCheck.compare(
            state: .draft,
            composer: composer,
            expected: MailboxDoorbell.text
        )
        return compared == .matches || compared == .notVisible
    }

    private func mailboxDeliveryIncludesStdin(surfaceId: UUID) -> Bool {
        mailboxDeliveryEffective(surfaceId: surfaceId).includesStdin
    }

    /// C11H-445: the panel's own `mailbox.delivery`, or the default for the
    /// live agent kind in it. The dispatcher reads the same policy.
    func mailboxDeliveryEffective(surfaceId: UUID) -> MailboxDeliveryPolicy.Effective {
        let store = PanelMetadataStore.shared
        return MailboxDeliveryPolicy.effective(
            delivery: store.metadataValue(workspaceId: id, surfaceId: surfaceId,
                                          key: MailboxDeliveryPolicy.deliveryKey) as? String,
            doorbell: store.metadataValue(workspaceId: id, surfaceId: surfaceId,
                                          key: MailboxDeliveryPolicy.doorbellKey) as? String,
            agentKind: surfaceActivityTerminalKind(panelId: surfaceId)
        )
    }

    private func mailboxDoorbellOptedOut(surfaceId: UUID) -> Bool {
        guard let raw = PanelMetadataStore.shared.metadataValue(
            workspaceId: id,
            surfaceId: surfaceId,
            key: MailboxDeliveryPolicy.doorbellKey
        ) as? String else { return false }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "off"
    }

    /// A ring refusal worth a dispatch line. Empty queues have no envelope to
    /// log; other repeated holds are coalesced. A rate cap is its own outcome.
    private func logMailboxDoorbell(
        surfaceId: UUID,
        entry: MailboxStdinBuffer.Entry,
        effect: MailboxDoorbell.Arrival
    ) {
        logMailboxDoorbellEffect(surfaceId: surfaceId, entries: [entry], effect: effect)
    }

    private func logMailboxDoorbellEffect(
        surfaceId: UUID,
        entries: [MailboxStdinBuffer.Entry],
        effect: MailboxDoorbell.Arrival
    ) {
        switch effect {
        case .ring:
            return
        case .deferRing(_):
            logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: entries, outcome: .doorbellSkipped, reason: "operator_active")
        case .keep(let reason):
            switch reason {
            case "no_mail":
                return
            case "rate_capped":
                logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: entries, outcome: .doorbellCapped, reason: reason)
            default:
                logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: entries, outcome: .doorbellSkipped, reason: reason)
            }
        }
    }

    /// One dispatch line per envelope per hold. The same reason on a later
    /// recheck stays quiet. A ring or a different reason logs again.
    private func logMailboxDoorbellEntriesOnce(
        surfaceId: UUID,
        entries: [MailboxStdinBuffer.Entry],
        outcome: MailboxDispatchLog.HandlerOutcome,
        reason: String
    ) {
        // C11H-237: a closed gate whose cause changes (the journal turn, then
        // the remote core's word) logs again, so status names the cause now.
        let cause = reason == "gate_closed" ? mailboxGateHold(surfaceId: surfaceId)?.code : nil
        let key = cause.map { "\(reason):\($0)" } ?? reason
        noteMailboxWait(surfaceId: surfaceId, outcome: outcome, reason: reason)
        let covered = mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds
        let fresh = entries.filter {
            // A later timer may observe the next working turn after submit.
            // It has no refused delivery to report for an already-covered id.
            !(outcome == .doorbellSkipped && covered.contains($0.id))
                && mailboxDoorbellLastReason[$0.id] != key
        }
        guard !fresh.isEmpty else { return }
        for entry in fresh {
            mailboxDoorbellLastReason[entry.id] = key
        }
        logMailboxDoorbellEntries(fresh, outcome: outcome, reason: reason)
    }

    private func logMailboxDoorbellEntries(
        _ entries: [MailboxStdinBuffer.Entry],
        outcome: MailboxDispatchLog.HandlerOutcome,
        reason: String,
        bytes: Int? = nil,
        route: MailboxNativeDoorbell.Route = .typed,
        why: String? = nil
    ) {
        if let panel = entries.first?.recipientPanelId { noteMailboxWait(surfaceId: panel, outcome: outcome, reason: reason) }
        if let seam = onMailboxDoorbellRowForTesting { entries.forEach { seam($0.id, outcome, reason, why) } }
        let hold = reason == "gate_closed"
            ? entries.first?.recipientPanelId.flatMap { mailboxWaitByPanel[$0] }.flatMap {
                MailboxStdinDelivery.GateHold.codes.contains($0.code) ? $0 : nil }
            : nil
        guard let dispatcher = mailboxDispatcher else { return }
        for entry in entries {
            let fallback = route == .typed ? mailboxNativeFallback.values.first { $0.ids.contains(entry.id) } : nil
            let nativeState = route == .typed && fallback == nil
                ? entry.recipientPanelId.flatMap(mailboxNativeState(surfaceId:)) : nil
            dispatcher.logStdinLifecycle(
                id: entry.id,
                recipient: entry.recipientName,
                outcome: outcome,
                bytes: bytes,
                reason: reason,
                route: route.rawValue,
                nativeRoute: fallback?.registration.route.rawValue,
                nativeFailure: fallback?.reason,
                recipientPanel: entry.recipientPanelId,
                nativeState: nativeState,
                hold: hold?.code,
                holdSince: hold?.since,
                why: why
            )
        }
    }

    /// C11H-237: why the panel's waiting mail is not rung, as `fleet` shows
    /// it. A closed gate names its cause (`journal_turn` or `working_edge`);
    /// any other hold its reason. A ring under way clears it.
    private func noteMailboxWait(surfaceId: UUID, outcome: MailboxDispatchLog.HandlerOutcome, reason: String) {
        // C11-712: the turn-unknown hold keeps the time it began across the rows between its looks, so the
        // panel can say when it has lasted too long.
        // The clock is for mail no ring has covered: covered mail is delivered and waits to be read.
        let covered = mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds
        mailboxTurnUnknownClock[surfaceId] = MailboxIdleScreen.holdClock(mailboxTurnUnknownClock[surfaceId],
            row: MailboxIdleScreen.holdRow(ring: outcome == .doorbell, reason: reason),
            queuedIds: mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId).map(\.id).filter { !covered.contains($0) },
            now: Date())
        switch outcome {
        case .doorbell:
            mailboxWaitByPanel.removeValue(forKey: surfaceId)
        case .doorbellSkipped, .doorbellCapped:
            if reason == "gate_closed", let hold = mailboxGateHold(surfaceId: surfaceId) {
                mailboxWaitByPanel[surfaceId] = hold
            } else if reason == MailboxIdleScreen.hold {
                mailboxWaitByPanel[surfaceId] = .init(code: reason, since: mailboxTurnUnknownClock[surfaceId]?.began ?? Date())
            } else if reason == MailboxDoorbell.dialogHold, let journal = mailboxJournalSnapshot(surfaceId),
                      MailboxStdinDelivery.journalAskOpen(journal) {
                // C11-751: a dialog the journal holds open has been open since the journal says.
                mailboxWaitByPanel[surfaceId] = .init(code: reason,
                    since: Date(timeIntervalSince1970: Double(journal.sinceMs) / 1000))
            } else {
                mailboxWaitByPanel[surfaceId] = .init(code: reason, since: nil)
            }
        default:
            return
        }
        // C11-712: past the ceiling, the panel's mailbox cell and drawer say that mail is waiting on an agent
        // c11 cannot tell is idle; at once for an agent whose idle screen c11 has no reader for. Any other
        // outcome on this panel's mail ends that line.
        let wait = mailboxWaitByPanel[surfaceId]
        MailboxBadgeStore.shared.setWait(panelId: surfaceId, wait.map { .init(code: $0.code, since: $0.since) })
        let ledger = mailboxStdinState.doorbell.ledger(for: surfaceId)
        MailboxBadgeStore.shared.setTurnUnknownHold(panelId: surfaceId, count: MailboxIdleScreen.panelCount(
            since: wait?.code == MailboxIdleScreen.hold ? wait?.since : nil, now: Date(),
            harness: surfaceActivityTerminalKind(panelId: surfaceId),
            queuedIds: mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId).map(\.id),
            coveredIds: ledger.coveredIds))
    }

    /// The live cause of a closed gate (`MailboxStdinDelivery.gateHold`).
    private func mailboxGateHold(surfaceId: UUID) -> MailboxStdinDelivery.GateHold? {
        guard let terminalPanel = panels[surfaceId] as? TerminalPanel else { return nil }
        let gate = mailboxDeliveryGate(surfaceId: surfaceId, terminalPanel: terminalPanel)
        let since = mailboxJournalSnapshot(surfaceId).map { Date(timeIntervalSince1970: Double($0.sinceMs) / 1000) }
        return MailboxStdinDelivery.gateHold(state: mailboxStdinState, surfaceId: surfaceId, gate: gate, journalSince: since)
    }

    /// Why a typed ring was not native, as the wrapper recorded it at launch
    /// (`mailbox.native_state`, e.g. `off:sandbox`). Only a short token
    /// enters the log, so metadata cannot write arbitrary text there.
    private func mailboxNativeState(surfaceId: UUID) -> String? {
        guard let raw = PanelMetadataStore.shared.metadataValue(
            workspaceId: id, surfaceId: surfaceId, key: "mailbox.native_state"
        ) as? String else { return nil }
        return MailboxDispatchLog.nativeStateToken(raw)
    }

    /// Deliver-path effect for a ring or a defer. A keep is re-armed by the
    /// delivery closure, which can see the cap ledger. Nothing here types a block.
    private func performMailboxDoorbell(
        surfaceId: UUID,
        terminalPanel: TerminalPanel,
        effect: MailboxDoorbell.Arrival
    ) {
        switch effect {
        case .ring:
            mailboxDoorbellDeferTokens.removeValue(forKey: surfaceId)
            startMailboxDoorbell(surfaceId: surfaceId, terminalPanel: terminalPanel)
        case .deferRing(let after):
            scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: after)
        case .keep:
            break
        }
    }

    /// Prompt-edge flush and every scheduled recheck. The agent is at its
    /// prompt; type the doorbell line if the safety checks allow it.
    private func ringMailboxDoorbellIfStillBuffered(surfaceId: UUID, busyTry: Int = 0) {
        guard mailboxStdinState.buffer.pendingCount(surfaceId: surfaceId) > 0 else { return }
        guard let terminalPanel = panels[surfaceId] as? TerminalPanel else {
            logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId),
                                         outcome: .doorbellSkipped, reason: "target_gone")
            return
        }
        let gate = mailboxDeliveryGate(surfaceId: surfaceId, terminalPanel: terminalPanel)
        let promptOpen = mailboxPromptGate(surfaceId: surfaceId, gate: gate) != .closed
            || (gate.nativeRoute && gate.nativeCanQueue && gate.ownsTerminal)
        if gate.inputTransactionActive && !gate.nativeRoute {
            let retry = promptOpen
            pruneMailboxDoorbellQueue(surfaceId: surfaceId) { workspace, live in
                workspace.logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: live, outcome: .doorbellSkipped, reason: "input_transaction")
                if retry, !live.isEmpty {
                    workspace.scheduleMailboxDoorbellRecheck(
                        surfaceId: surfaceId,
                        after: MailboxDoorbellSequence.shortRecheck
                    )
                }
            }
            return
        }
        guard promptOpen else {
            let heldUntil = MailboxStdinDelivery.heldUntil(state: mailboxStdinState, surfaceId: surfaceId, gate: gate)
            pruneMailboxDoorbellQueue(surfaceId: surfaceId) { workspace, live in
                workspace.logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: live, outcome: .doorbellSkipped,
                    reason: MailboxStdinDelivery.closedGateReason(state: workspace.mailboxStdinState, surfaceId: surfaceId, gate: gate))
                MailboxBadgeStore.shared.setDraftHold(
                    panelId: surfaceId,
                    count: MailboxHoldNotice.holdAfterClosedGate()
                )
                if let heldUntil, !live.isEmpty {
                    workspace.scheduleMailboxDoorbellDecayRecheck(surfaceId: surfaceId, deadline: heldUntil)
                }
            }
            return
        }
        var input = mailboxDoorbellInput(
            surfaceId: surfaceId,
            terminalPanel: terminalPanel,
            capturePrompt: false
        )
        var busyExhausted = false
        var stranded = false
        var composerCheck: FeedAnswerComposerCheck?
        var lineLook: MailboxStrandedLineLook?
        // C11H-306: a headless line held as stranded is read too (read-only, never retyped): a read that finds the
        // composer without it is the only thing that can end that hold while the agent stays idle.
        if MailboxDoorbell.needsPrompt(input) || MailboxDoorbellSequence.needsStrandedLook(input)
            || (input.headless && input.headlessStranded) {
            if input.headless {
                // C11H-306: hc's status, then a read of hc's paint. While the read is under way there is nothing
                // to decide; its completion looks again.
                guard let read = mailboxHeadlessRead(terminalPanel) else { return }
                input.prompt = read.prompt
                input.headlessHold = read.hold
                if read.prompt == .draft, let composer = read.composer {
                    let compared = FeedAnswerComposerCheck.compare(
                        state: .draft,
                        composer: composer,
                        expected: MailboxDoorbell.text
                    )
                    composerCheck = compared
                    stranded = compared == .matches || compared == .notVisible
                }
            } else if let captured = mailboxDoorbellCapture(terminalPanel: terminalPanel) {
                input.prompt = captured.state
                input.idleScreen = captured.idleScreen
                if captured.state == .draft, let composer = captured.composer {
                    let compared = FeedAnswerComposerCheck.compare(
                        state: .draft,
                        composer: composer,
                        expected: MailboxDoorbell.text
                    )
                    composerCheck = compared
                    stranded = compared == .matches || compared == .notVisible
                }
            } else if MailboxDoorbellSequence.shouldRetryBusy(tryIndex: busyTry) {
                scheduleMailboxDoorbellRecheck(
                    surfaceId: surfaceId,
                    after: MailboxDoorbellSequence.busyRetryGap,
                    busyTry: busyTry + 1
                )
                return
            } else {
                input.prompt = nil
                busyExhausted = true
            }
        }
        if composerCheck == .matches {
            // C11-748: c11's own line, whole. Before a Return is pressed on it, nobody else's input may be in
            // the composer undrawn: another writer's, or the operator's since the line went out.
            let facts = MailboxStrandedLineLook(othersCount: mailboxOthersCount(terminalPanel),
                                                operatorKeyAt: terminalPanel.surface.lastOperatorKeyAt,
                                                operatorInputAt: terminalPanel.surface.lastOperatorInputAt)
            lineLook = facts
            input.othersUnsettled = mailboxOthersUnsettled(surfaceId: surfaceId, terminalPanel: terminalPanel,
                                                           counted: facts.othersCount, now: input.now)
            input.operatorSettle = MailboxDoorbellSequence.operatorSettle(
                atLine: mailboxStdinState.doorbell.ledger(for: surfaceId).lineStamps,
                keyAt: facts.operatorKeyAt, inputAt: facts.operatorInputAt, now: input.now)
        }
        if !busyExhausted {
            let pending = MailboxDoorbellSequence.strandedPendingAfterRead(
                current: input.strandedPending,
                prompt: input.prompt,
                composer: composerCheck
            )
            // C11H-306: a headless read that shows the composer without the line ends its stranded hold too.
            let clearsHeadless = input.headless && input.prompt != nil && !pending
            mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                MailboxDoorbellSequence.recordRead(pending: pending, clearsHeadless: clearsHeadless, in: &ledger)
            }
            if clearsHeadless { input.headlessStranded = false }
        }
        // C11H-306: a headless stranded line read back exactly gets its bare Return, under every other ring check
        // (the hold itself is what this look is resolving, so it does not count against it).
        if input.headless, composerCheck == .matches {
            var probe = input
            probe.headlessStranded = false
            if MailboxDoorbellSequence.submitsStranded(probe, composer: composerCheck) {
                submitHeadlessStrandedReturn(surfaceId: surfaceId, terminalPanel: terminalPanel, epoch: input.epoch,
                                             look: lineLook)
                return
            }
        }
        let decision: MailboxDoorbell.Decision
        switch MailboxDoorbellSequence.look(input, composer: composerCheck, busyExhausted: busyExhausted) {
        case .submitStranded where input.headless:
            decision = .skip(reason: "stranded")
        case .submitStranded:
            submitStrandedMailboxDoorbell(surfaceId: surfaceId, terminalPanel: terminalPanel, epoch: input.epoch,
                                          look: lineLook)
            return
        case .decide(let looked):
            decision = looked
        }
        let plan = mailboxDoorbellPlan(
            decision: decision,
            surfaceId: surfaceId,
            epoch: input.epoch,
            busyExhausted: busyExhausted,
            strandedDoorbell: stranded
        )
        applyBufferedDoorbell(surfaceId: surfaceId, terminalPanel: terminalPanel, plan: plan)
    }

    /// C11-748: the panel's count of other writers' input since it started: writes through its input port by
    /// anyone but the mailbox doorbell, and keys sent over the socket (`c11 send-key`: a Ctrl+U there moves no
    /// operator stamp and is no port write, yet it changes the composer). Nil when c11 cannot count for this
    /// panel (no hc session): the stranded Return is then judged as it was before the count existed.
    private func mailboxOthersCount(_ terminalPanel: TerminalPanel) -> UInt64? {
        if let seam = mailboxOthersCountForTesting { return seam(terminalPanel.id) }
        return Self.mailboxOthersCount(terminalPanel.surface)
    }

    private static func mailboxOthersCount(_ surface: TerminalSurface) -> UInt64? {
        guard let policy = surface.hcSession?.disconnectedInput else { return nil }
        return policy.writesByOthers &+ surface.socketKeyWrites
    }

    /// C11-748: whether another writer's input may sit in the composer undrawn behind c11's line
    /// (`MailboxDoorbellSequence.othersSettle`), or is at the panel's input port or queued for it now. The
    /// ledger keeps the note for the next look.
    private func mailboxOthersUnsettled(surfaceId: UUID, terminalPanel: TerminalPanel, counted: UInt64?,
                                        now: Date) -> Bool {
        let note = mailboxStdinState.doorbell.ledger(for: surfaceId).othersNote
        let settle = MailboxDoorbellSequence.othersSettle(note: note, counted: counted, now: now)
        if settle.note != note {
            mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0.othersNote = settle.note }
        }
        let surface = terminalPanel.surface
        let onItsWay = surface.hcSession?.disconnectedInput?.hasSubmitInFlightByOthers == true || surface.hasHCInputWaiting
        return settle.unsettled || onItsWay
    }

    /// Idle-edge and recheck. A keep leaves the queue. The inbox stat already
    /// dropped ids a drain claimed. The re-arm, when there is one, goes back
    /// through the buffered ring.
    private func applyBufferedDoorbell(
        surfaceId: UUID,
        terminalPanel: TerminalPanel,
        plan: MailboxDoorbellSequence.Plan
    ) {
        switch plan.arrival {
        case .ring:
            mailboxDoorbellDeferTokens.removeValue(forKey: surfaceId)
            startMailboxDoorbell(surfaceId: surfaceId, terminalPanel: terminalPanel)
            scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
        case .deferRing:
            pruneMailboxDoorbellQueue(surfaceId: surfaceId) { workspace, live in
                guard !live.isEmpty else { return }
                workspace.logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: live, outcome: .doorbellSkipped, reason: "operator_active")
                workspace.scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
            }
        case .keep:
            pruneMailboxDoorbellQueue(surfaceId: surfaceId) { workspace, live in
                guard !live.isEmpty else { return }
                if case .keep(let reason) = plan.arrival,
                   MailboxHoldNotice.loggedSkipReason(decisionReason: reason, relook: plan.relook) != reason {
                    workspace.logMailboxDoorbellEntriesOnce(
                        surfaceId: surfaceId,
                        entries: live,
                        outcome: .doorbellSkipped,
                        reason: MailboxHoldNotice.loggedSkipReason(decisionReason: reason, relook: plan.relook)
                    )
                } else {
                    workspace.logMailboxDoorbellEffect(surfaceId: surfaceId, entries: live, effect: plan.arrival)
                }
                workspace.logMailboxDoorbellRelook(live, plan: plan, surfaceId: surfaceId)
                workspace.scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
            }
        }
    }

    /// One dispatch line per held-composer look, named for the oldest unread
    /// envelope, so an agent reading the log can see the watch is alive. The
    /// series (5, 15, 30, then 60 s) bounds how often it writes.
    private func logMailboxDoorbellRelook(
        _ entries: [MailboxStdinBuffer.Entry],
        plan: MailboxDoorbellSequence.Plan,
        surfaceId: UUID
    ) {
        guard let reason = plan.relook,
              case .after(let next) = plan.rearm,
              let entry = MailboxDoorbellSequence.relookEntry(
                  entries,
                  relook: reason,
                  coveredIds: mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds
              ),
              let dispatcher = mailboxDispatcher else { return }
        dispatcher.logStdinRecheck(
            id: entry.id,
            recipient: entry.recipientName,
            reason: reason,
            nextMs: Int((next * 1000).rounded()),
            recipientPanel: entry.recipientPanelId ?? surfaceId
        )
        let covered = mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds
        if let count = MailboxHoldNotice.draftHoldCount(
            relook: reason,
            queuedIds: entries.map(\.id),
            coveredIds: covered
        ) {
            MailboxBadgeStore.shared.setDraftHold(panelId: surfaceId, count: count)
        }
    }

    /// Drop envelopes a drain already claimed, then run `then` with what is
    /// still unread. The stat is off the main actor. A hold is logged only
    /// for the mail that is still in the inbox root.
    private func pruneMailboxDoorbellQueue(
        surfaceId: UUID,
        then: @escaping (Workspace, [MailboxStdinBuffer.Entry]) -> Void
    ) {
        let queued = mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId)
        if mailboxDispatcher == nil, mailboxQueueLiveWithoutDispatcherForTesting, !queued.isEmpty {
            then(self, queued)
            return
        }
        guard !queued.isEmpty, let dispatcher = mailboxDispatcher else {
            if queued.isEmpty {
                mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                    ledger.draftWatch = MailboxDoorbellSequence.draftWatchAfterPrune(
                        watch: ledger.draftWatch,
                        liveIds: []
                    )
                }
                MailboxBadgeStore.shared.setDraftHold(panelId: surfaceId, count: 0)
            }
            then(self, [])
            return
        }
        let ids = queued.map(\.id)
        let owner = mailboxDoorbellOwner(surfaceId: surfaceId)
        let origin = id
        Self.mailboxPushIOQueue.async {
            let live = MailboxStdinDelivery.pendingIDs(queued, stateURL: dispatcher.stateURL,
                                                       workspaceId: origin, panelId: surfaceId)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let workspace = owner.workspace else { return }
                    let gone = MailboxDoorbellSequence.droppedIds(snapshot: ids, stillPending: live)
                    workspace.removeReadMailboxDoorbellEntries(surfaceId: surfaceId, ids: gone)
                    let remaining = workspace.mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId)
                    workspace.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                        ledger.draftWatch = MailboxDoorbellSequence.draftWatchAfterPrune(
                            watch: ledger.draftWatch,
                            liveIds: MailboxDoorbellSequence.unreadIds(in: remaining)
                        )
                    }
                    then(workspace, remaining)
                    let covered = workspace.mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds
                    let uncovered = MailboxHoldNotice.uncoveredCount(
                        queuedIds: remaining.map(\.id),
                        coveredIds: covered
                    )
                    if uncovered == 0 {
                        workspace.clearDraftHoldIndicator(surfaceId: surfaceId)
                    } else if MailboxBadgeStore.shared.draftHoldCount(panelId: surfaceId) > 0 {
                        MailboxBadgeStore.shared.setDraftHold(panelId: surfaceId, count: uncovered)
                    }
                }
            }
        }
    }

    private func clearDraftHoldIndicator(surfaceId: UUID) {
        MailboxBadgeStore.shared.setDraftHold(panelId: surfaceId, count: 0)
    }

    /// A successful invitation remains the final delivery event after recv.
    /// Uncovered mail that vanished before typing records one read outcome, then
    /// forgets its coalescing key along with the queue entry.
    private func removeReadMailboxDoorbellEntries(surfaceId: UUID, ids: [String]) {
        let covered = mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds
        for id in ids {
            if let entry = mailboxStdinState.buffer.removeQueued(surfaceId: surfaceId, id: id),
               !covered.contains(id) {
                logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: [entry], outcome: .skipped, reason: "already_read")
            }
            mailboxDoorbellLastReason.removeValue(forKey: id)
        }
    }

    /// Run the sequence and keep its draft backoff on the ledger. The timer
    /// is the effect; the watch is what makes the next look the next step.
    private func mailboxDoorbellPlan(
        decision: MailboxDoorbell.Decision,
        surfaceId: UUID,
        epoch: String,
        busyExhausted: Bool,
        strandedDoorbell: Bool
    ) -> MailboxDoorbellSequence.Plan {
        let ledger = mailboxStdinState.doorbell.ledger(for: surfaceId)
        let unreadIds = MailboxDoorbellSequence.unreadIds(
            in: mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId)
        )
        let plan = MailboxDoorbellSequence.plan(
            decision: decision,
            attempts: ledger.attempts,
            now: Date(),
            busyExhausted: busyExhausted,
            strandedDoorbell: strandedDoorbell,
            draftWatch: ledger.draftWatch,
            epoch: epoch,
            unreadIds: unreadIds,
            coveredIds: ledger.coveredIds,
            turnlessReringAt: mailboxTurnlessReringAt(surfaceId: surfaceId, epoch: epoch)
        )
        mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
            // C11H-327: a ring ends the held series unless it is refused before its text, which continues it.
            if decision == .ring { ledger.seriesBeforeRing = ledger.draftWatch }
            ledger.draftWatch = plan.draftWatch
        }
        return plan
    }

    /// When once-per-idle stops holding a panel whose idle period no edge
    /// has closed since its last ring (C11-555, C11H-163).
    private func mailboxTurnlessReringAt(surfaceId: UUID, epoch: String) -> Date? {
        MailboxDoorbellSequence.turnlessReringAt(
            ledger: mailboxStdinState.doorbell.ledger(for: surfaceId),
            epoch: epoch
        )
    }

    private func scheduleMailboxDoorbellRearm(
        surfaceId: UUID,
        rearm: MailboxDoorbellSequence.Rearm,
        busyTry: Int = 0
    ) {
        let delay: TimeInterval
        switch rearm {
        case .none:
            return
        case .after(let interval):
            delay = interval
        case .at(let date):
            delay = date.timeIntervalSinceNow
        }
        scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: delay, busyTry: busyTry)
    }

    private func scheduleMailboxDoorbellRecheck(
        surfaceId: UUID,
        after: TimeInterval,
        busyTry: Int = 0
    ) {
        let token = UUID()
        mailboxDoorbellDeferTokens[surfaceId] = token
        let delay = mailboxDoorbellLookDelay(after)
        mailboxDoorbellDeferDue[token] = Date().addingTimeInterval(delay)
        onMailboxDoorbellRecheckScheduledForTesting?(surfaceId, after)
        let owner = mailboxDoorbellOwner(surfaceId: surfaceId)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.mailboxDoorbellDeferDue.removeValue(forKey: token)
            owner.workspace?.recheckMailboxDoorbell(surfaceId: surfaceId, token: token, busyTry: busyTry)
        }
    }

    /// The wall-clock delay of a look asked for `after` seconds from now (tests scale it).
    private func mailboxDoorbellLookDelay(_ after: TimeInterval) -> TimeInterval {
        max(after * (mailboxDoorbellDelayScaleForTesting ?? 1), mailboxDoorbellDelayScaleForTesting == nil ? 0.05 : 0.001)
    }

    /// C11-748: whether a look is already scheduled for this panel no later than `within` seconds from now.
    private func mailboxDoorbellLookIsDue(surfaceId: UUID, within: TimeInterval) -> Bool {
        guard let token = mailboxDoorbellDeferTokens[surfaceId], let due = mailboxDoorbellDeferDue[token] else { return false }
        return due <= Date().addingTimeInterval(mailboxDoorbellLookDelay(within))
    }

    /// One scheduled look. Ring if the prompt is still open. Never paste a block.
    private func recheckMailboxDoorbell(surfaceId: UUID, token: UUID, busyTry: Int) {
        guard mailboxDoorbellDeferTokens[surfaceId] == token else { return }
        mailboxDoorbellDeferTokens.removeValue(forKey: surfaceId)
        ringMailboxDoorbellIfStillBuffered(surfaceId: surfaceId, busyTry: busyTry)
    }

    /// A typed fallback may have been left buffered while an OpenCode v2
    /// route was unbound. When the TUI later confirms its exact root, schedule
    /// one fresh gate read so mail is not stranded when native delivery is off.
    func recheckMailboxDoorbellAfterOpenCodeRouteBound(surfaceId: UUID) {
        guard mailboxStdinState.buffer.pendingCount(surfaceId: surfaceId) > 0 else { return }
        scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: MailboxDoorbellSequence.shortRecheck)
    }

    /// C11-710: a pause on the panel's input lifted (Retry input, `c11 retry-input`, or c11 undoing its own
    /// doorbell line). Mail held behind the pause is looked at once, now, instead of at the next envelope.
    func recheckMailboxDoorbellAfterInputResumed(surfaceId: UUID) {
        guard mailboxStdinState.buffer.pendingCount(surfaceId: surfaceId) > 0 else { return }
        scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: MailboxDoorbellSequence.shortRecheck)
    }

    /// Confirm the inbox still holds the queued mail, then type the line.
    /// The check is off the main actor. It does not claim. The idle period
    /// is marked only once typing starts, so a missed surface does not
    /// consume it.
    private func startMailboxDoorbell(surfaceId: UUID, terminalPanel _: TerminalPanel) {
        onMailboxDoorbellRingForTesting?(surfaceId)
        // The composer is no longer a draft, or this ring would not have started.
        // Clearing the indicator does not type into or clear the composer.
        MailboxBadgeStore.shared.setDraftHold(panelId: surfaceId, count: 0)
        retryCarriedMailboxClaim(surfaceId: surfaceId)
        // C11H-184: mail a surviving bridge still holds is not offered twice.
        let held = mailboxCarriedHeldIds(surfaceId: surfaceId)
        let queued = mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId).filter { !held.contains($0.id) }
        guard !queued.isEmpty, let dispatcher = mailboxDispatcher else { return }
        mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
            ledger.reserve()
        }
        let nativeRoute = registeredNativeMailbox(surfaceId: surfaceId)
        let owner = mailboxDoorbellOwner(surfaceId: surfaceId)
        let origin = id
        Self.mailboxPushIOQueue.async {
            let live = MailboxStdinDelivery.pendingIDs(queued, stateURL: dispatcher.stateURL,
                                                       workspaceId: origin, panelId: surfaceId)
            let sources = MailboxStdinDelivery.inlineSources(queued.filter { live.contains($0.id) }, stateURL: dispatcher.stateURL,
                                                             workspaceId: origin, panelId: surfaceId)
            let inline = nativeRoute?.supportsInlineMail == true ? MailboxInlineBatch.compose(sources: sources) : nil
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let workspace = owner.workspace else { return }
                    workspace.finishMailboxDoorbellStat(
                        surfaceId: surfaceId,
                        queued: queued,
                        liveIds: live,
                        nativeRoute: nativeRoute,
                        inline: inline,
                        inlineSources: sources
                    )
                }
            }
        }
    }

    private func finishMailboxDoorbellStat(
        surfaceId: UUID,
        queued: [MailboxStdinBuffer.Entry],
        liveIds: Set<String>,
        nativeRoute: MailboxNativeDoorbell.Registration?,
        inline: MailboxInlineBatch?,
        inlineSources: [MailboxInlineBatch.Source]
    ) {
        let goneIds = Set(MailboxDoorbellSequence.droppedIds(
            snapshot: queued.map(\.id),
            stillPending: liveIds
        ))
        removeReadMailboxDoorbellEntries(surfaceId: surfaceId, ids: queued.map(\.id).filter { goneIds.contains($0) })
        let live = queued.filter { !goneIds.contains($0.id) }
        guard !live.isEmpty, let terminalPanel = panels[surfaceId] as? TerminalPanel else {
            mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
            logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: live, outcome: .doorbellSkipped, reason: "target_gone")
            if mailboxStdinState.buffer.pendingCount(surfaceId: surfaceId) > 0 {
                scheduleMailboxDoorbellRecheck(
                    surfaceId: surfaceId,
                    after: MailboxDoorbellSequence.shortRecheck
                )
            }
            return
        }
        if let nativeRoute {
            deliverNativeMailbox(surfaceId: surfaceId, terminalPanel: terminalPanel, queued: live, registration: nativeRoute,
                                 inline: inline, inlineSources: inlineSources)
        } else {
            if let failed = mailboxNativeFallback[surfaceId],
               failed.holdTypedLook(
                   unreadIDs: Set(live.map(\.id)),
                   coveredIDs: mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds,
                   skip: {
                       mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
                       logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: live,
                                                     outcome: .doorbellSkipped, reason: "native_attempt_unconfirmed")
                   },
                   recheck: { delay in
                       if let entry = live.first(where: { failed.ids.contains($0.id) }) {
                           mailboxDispatcher?.logStdinRecheck(id: entry.id, recipient: entry.recipientName,
                               reason: "native_hold", nextMs: Int((delay * 1000).rounded()), recipientPanel: surfaceId)
                       }
                       scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: delay)
                   }) {
                return
            }
            typeMailboxDoorbell(surfaceId: surfaceId, terminalPanel: terminalPanel, queued: live)
        }
    }

    /// Only the current foreground harness can use a stream, including after
    /// PID reuse, /new, reconnect, or a second harness in this panel.
    private func registeredNativeMailbox(surfaceId: UUID, arrivingID: String? = nil) -> MailboxNativeDoorbell.Registration? {
        guard let registration = MailboxNativeDoorbell.shared.registration(panelID: surfaceId),
              registration.matches(process: mailboxStdinState.buffer.agentProcess(surfaceId: surfaceId),
                                   kind: surfaceActivityTerminalKind(panelId: surfaceId) ?? ""),
              mailboxAgentOwnsTerminal(surfaceId: surfaceId) else { return nil }
        if let failed = mailboxNativeFallback[surfaceId] {
            let unread = Set(mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId).map(\.id))
            if failed.blocksNative(registrationID: registration.id, unreadIDs: unread,
                                   coveredIDs: mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds,
                                   arrivingID: arrivingID) { return nil }
        }
        return registration
    }

    /// Capability, not current readiness: a draft or running turn can delay
    /// a supported route, while an unsupported harness cannot ever be typed.
    func mailboxDoorbellUnavailableReason(surfaceId: UUID) -> String? {
        guard panels[surfaceId] is TerminalPanel else { return "not_terminal" }
        guard mailboxDeliveryIncludesStdin(surfaceId: surfaceId) else { return "stdin_delivery_disabled" }
        if registeredNativeMailbox(surfaceId: surfaceId) != nil { return nil }
        return PromptInputClassifier.supportsComposer(harness: surfaceActivityTerminalKind(panelId: surfaceId))
            ? nil : "no_reader_or_native_route"
    }

    func nativeMailboxRouteChanged(surfaceId: UUID) {
        defer { retryCarriedMailboxClaim(surfaceId: surfaceId) }
        let registration = MailboxNativeDoorbell.shared.registration(panelID: surfaceId)
        let current = registration?.id
        if mailboxNativeIdentity[surfaceId] != current {
            mailboxNativeIdentity[surfaceId] = current
            if let registration {
                // A new session in the same TUI process clears its failure
                // hold, while preserving accepted IDs from the previous root.
                mailboxNativeFallback.removeValue(forKey: surfaceId)
                let process = MailboxStdinBuffer.AgentProcess(
                    pid: registration.agentPID,
                    startTime: registration.processStart
                )
                if MailboxNativeDoorbell.shouldResetCoverage(
                    previousProcess: mailboxNativeProcessIdentity[surfaceId],
                    currentProcess: process
                ) {
                    mailboxNativeProcessIdentity[surfaceId] = process
                    mailboxNativeAttempts.removeValue(forKey: surfaceId)
                    let covered = mailboxNativeCovered.removeValue(forKey: surfaceId) ?? []
                    mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                        ledger.coveredIds.subtract(covered)
                        if !covered.isEmpty { ledger.rungEpoch = nil }
                    }
                }
            }
        }
        ringMailboxDoorbellIfStillBuffered(surfaceId: surfaceId)
    }

    private func deliverNativeMailbox(surfaceId: UUID, terminalPanel: TerminalPanel,
                                      queued: [MailboxStdinBuffer.Entry], registration: MailboxNativeDoorbell.Registration,
                                      inline: MailboxInlineBatch? = nil, inlineSources: [MailboxInlineBatch.Source] = []) {
        var input = mailboxDoorbellInput(surfaceId: surfaceId, terminalPanel: terminalPanel, capturePrompt: false)
        input.inFlight = false // This invocation owns the inbox-stat reservation.
        let gate = mailboxDeliveryGate(surfaceId: surfaceId, terminalPanel: terminalPanel)
        let open = mailboxPromptGate(surfaceId: surfaceId, gate: gate) != .closed || (registration.canQueue && gate.ownsTerminal)
        guard registeredNativeMailbox(surfaceId: surfaceId)?.id == registration.id,
              open, MailboxDoorbell.decide(input) == .ring else {
            mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
            // Re-enter policy, never jump directly to typing after a native miss.
            ringMailboxDoorbellIfStillBuffered(surfaceId: surfaceId)
            return
        }
        let unreadIDs = Set(queued.map(\.id))
        var ids = unreadIDs
        var entries = queued
        var attemptID: UUID?
        if registration.route == .opencodePlugin && registration.supportsAttemptReplay {
            let process = MailboxStdinBuffer.AgentProcess(pid: registration.agentPID, startTime: registration.processStart)
            guard let attempt = MailboxNativeDoorbell.attemptToSend(
                previous: mailboxNativeAttempts[surfaceId], process: process, unreadIDs: unreadIDs,
                coveredIDs: mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds,
                relook: {
                    mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
                    // Same as the miss guard above: mail that arrived during
                    // the inbox hop is captured by a fresh look, never sent.
                    ringMailboxDoorbellIfStillBuffered(surfaceId: surfaceId)
                }
            ) else { return }
            mailboxNativeAttempts[surfaceId] = attempt
            attemptID = attempt.id
            ids = attempt.ids
            entries = queued.filter { attempt.ids.contains($0.id) }
        }
        // Mail past the batch budget stays queued, outside this attempt's
        // coverage, and rings at the next idle.
        if let inline {
            ids = Set(inline.ids)
            entries = queued.filter { ids.contains($0.id) }
        }
        let bytes = inline?.text.utf8.count ?? MailboxDoorbell.text.utf8.count
        let epoch = input.epoch
        let token = UUID()
        mailboxNativeInFlight[surfaceId] = token
        let startedAt = Date()
        mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0.beginAttempt(at: startedAt, epoch: epoch) }
        logMailboxDoorbellEntries(entries, outcome: .doorbell, reason: "started", bytes: bytes, route: registration.route)
        let owner = mailboxDoorbellOwner(surfaceId: surfaceId)
        MailboxNativeDoorbell.shared.deliver(registration, attemptID: attemptID, inlineText: inline?.text,
            inlineIDs: inline?.ids ?? [],
            diagnostic: { [log = mailboxDispatcher?.log, workspaceID = id] diagnostic in
                log?.recordNativeFailure(diagnostic, workspaceID: workspaceID)
            }
        ) { result, settled in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let workspace = owner.workspace, workspace.panels[surfaceId] != nil else { settled(); return }
                    let ownsAttempt = workspace.mailboxNativeInFlight[surfaceId] == token
                    if ownsAttempt {
                        workspace.mailboxNativeInFlight.removeValue(forKey: surfaceId)
                        workspace.mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
                    }
                    let recordAcceptance: (Bool, Bool) -> Void = { late, alreadyAdmitted in
                        var covered = workspace.mailboxNativeCovered[surfaceId] ?? []
                        var isCurrent = false
                        workspace.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                            isCurrent = MailboxNativeDoorbell.recordAcceptance(ids, registrationID: registration.id,
                                currentRegistrationID: MailboxNativeDoorbell.shared.registration(panelID: surfaceId)?.id,
                                nativeCovered: &covered, ledger: &ledger,
                                rearmEpoch: alreadyAdmitted ? epoch : nil)
                        }
                        workspace.mailboxNativeCovered[surfaceId] = covered
                        if let attemptID, workspace.mailboxNativeAttempts[surfaceId]?.id == attemptID {
                            workspace.mailboxNativeAttempts.removeValue(forKey: surfaceId)
                        }
                        guard isCurrent else { settled(); return }
                        if alreadyAdmitted {
                            workspace.logMailboxDoorbellEntries(entries, outcome: .doorbell,
                                reason: "native_already_admitted", bytes: bytes, route: registration.route)
                        } else {
                            workspace.mailboxStdinState.buffer.noteNativeTurnStarted(surfaceId: surfaceId, at: startedAt)
                            workspace.logMailboxDoorbellEntries(entries, outcome: .doorbell,
                                reason: late ? "native_late_accept" : "submitted", bytes: bytes, route: registration.route)
                        }
                        settled()
                        if late { return }
                    }
                    switch result {
                    case .accepted(let late):
                        recordAcceptance(late, false)
                        if inline != nil {
                            workspace.claimInlineMailbox(surfaceId: surfaceId, entries: entries,
                                                         sources: inlineSources.filter { ids.contains($0.id) })
                        }
                    case .alreadyAdmitted:
                        recordAcceptance(false, true)
                    case .queued:
                        guard ownsAttempt else { return }
                        // A turn the gate had not seen is running. The next
                        // idle looks again if a Stop drain has not claimed it.
                        workspace.mailboxStdinState.buffer.noteNativeTurnStarted(surfaceId: surfaceId, at: startedAt)
                        workspace.logMailboxDoorbellEntries(entries, outcome: .doorbell, reason: "native_queued",
                                                            bytes: bytes, route: registration.route)
                    case .failed(let reason):
                        guard ownsAttempt else { return }
                        if reason == "native_not_ready" || reason == "native_session_conflict",
                           let attemptID, workspace.mailboxNativeAttempts[surfaceId]?.id == attemptID {
                            workspace.mailboxNativeAttempts.removeValue(forKey: surfaceId)
                        }
                        if MailboxNativeDoorbell.failureSticksToTypedGate(route: registration.route, reason: reason) {
                            workspace.mailboxNativeFallback[surfaceId] = MailboxNativeDoorbell.Fallback(registration: registration, ids: ids, reason: reason)
                        }
                        workspace.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                            if ledger.rungEpoch == epoch { ledger.rungEpoch = nil }
                        }
                        workspace.logMailboxDoorbellEntries(entries, outcome: .doorbellFailed, reason: reason, route: registration.route)
                    }
                    // This runs the same typed turn/composer checks after failure,
                    // and sees mail that arrived during a successful native request.
                    workspace.ringMailboxDoorbellIfStillBuffered(surfaceId: surfaceId)
                }
            }
        }
    }

    /// The harness took the text, so the envelopes are read. This runs for a
    /// late confirmation too, after the typed doorbell may have rung: `recv`
    /// and this claim race on one rename, and the loser records nothing.
    private func claimInlineMailbox(surfaceId: UUID, entries: [MailboxStdinBuffer.Entry],
                                    sources: [MailboxInlineBatch.Source]) {
        let names = Dictionary(entries.map { ($0.id, $0.recipientName) }, uniquingKeysWith: { first, _ in first })
        let owner = mailboxDoorbellOwner(surfaceId: surfaceId)
        Self.mailboxPushIOQueue.async {
            MailboxInlineBatch.claim(sources: sources, panelId: surfaceId,
                                     recipient: { names[$0] ?? surfaceId.uuidString.lowercased() })
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    owner.workspace?.removeReadMailboxDoorbellEntries(surfaceId: surfaceId, ids: sources.map(\.id))
                }
            }
        }
    }

    /// C11H-184: inline mail a surviving Claude bridge still holds from an
    /// earlier c11 process (its `holding` frame). While the hold lasts those
    /// envelopes are not offered again; the bridge's carried acceptance claims
    /// them. The hold matches the bridge's queued window.
    struct MailboxCarriedHold: Equatable {
        static let lifetime: TimeInterval = 300
        let registrationID: UUID
        let ids: Set<String>
        let until: Date
    }

    func noteCarriedInlineHold(registration: MailboxNativeDoorbell.Registration, ids: [String]) {
        let surfaceId = registration.panelID
        guard panels[surfaceId] is TerminalPanel, !ids.isEmpty,
              MailboxNativeDoorbell.shared.registration(panelID: surfaceId)?.id == registration.id else { return }
        let until = Date().addingTimeInterval(MailboxCarriedHold.lifetime)
        let prior = mailboxCarriedHolds[surfaceId].flatMap { $0.registrationID == registration.id ? $0.ids : nil } ?? []
        mailboxCarriedHolds[surfaceId] = MailboxCarriedHold(registrationID: registration.id, ids: prior.union(ids), until: until)
        // Unconfirmed when the hold ends: the mail is offered again then. Its
        // own timer, so a later ring cannot cancel it.
        DispatchQueue.main.asyncAfter(deadline: .now() + MailboxCarriedHold.lifetime + 1) { [weak self] in
            guard let self, self.mailboxCarriedHolds[surfaceId]?.until == until else { return }
            self.mailboxCarriedHolds.removeValue(forKey: surfaceId)
            if self.mailboxStdinState.buffer.pendingCount(surfaceId: surfaceId) > 0 {
                self.ringMailboxDoorbellIfStillBuffered(surfaceId: surfaceId)
            }
        }
    }

    /// Ids held for the panel's current bridge. An ended or superseded hold is dropped.
    func mailboxCarriedHeldIds(surfaceId: UUID, now: Date = Date()) -> Set<String> {
        guard let hold = mailboxCarriedHolds[surfaceId] else { return [] }
        guard now < hold.until,
              MailboxNativeDoorbell.shared.registration(panelID: surfaceId)?.id == hold.registrationID else {
            mailboxCarriedHolds.removeValue(forKey: surfaceId)
            return []
        }
        return hold.ids
    }

    /// C11H-184: the bridge confirmed mail an earlier c11 process sent it.
    /// Its report is not ownership: the kernel must agree that its agent owns
    /// this terminal (`registeredNativeMailbox`), as for any delivery, so a
    /// claim that arrives before the relearn waits for it. Only envelopes
    /// still unread in one of this panel's inboxes are claimed.
    func claimCarriedInlineMailbox(registration: MailboxNativeDoorbell.Registration, ids: [String]) {
        let surfaceId = registration.panelID
        guard panels[surfaceId] is TerminalPanel, !ids.isEmpty,
              MailboxNativeDoorbell.shared.registration(panelID: surfaceId)?.id == registration.id else { return }
        guard registeredNativeMailbox(surfaceId: surfaceId)?.id == registration.id else {
            mailboxCarriedClaims[surfaceId] = (registration, ids, Date().addingTimeInterval(MailboxCarriedHold.lifetime))
            return
        }
        mailboxCarriedClaims.removeValue(forKey: surfaceId)
        guard let dispatcher = mailboxDispatcher else { return }
        if let hold = mailboxCarriedHolds[surfaceId] {
            let rest = hold.ids.subtracting(ids)
            mailboxCarriedHolds[surfaceId] = rest.isEmpty ? nil
                : MailboxCarriedHold(registrationID: hold.registrationID, ids: rest, until: hold.until)
        }
        let wanted = Set(ids)
        let entries = mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId).filter { wanted.contains($0.id) }
        let known = Set(entries.map(\.id))
        let unknown = ids.filter { !known.contains($0) }
        let stateURL = dispatcher.stateURL, workspaceID = id
        let knownSources = MailboxStdinDelivery.inlineSources(entries, stateURL: stateURL,
                                                              workspaceId: workspaceID, panelId: surfaceId)
        if !entries.isEmpty {
            logMailboxDoorbellEntries(entries, outcome: .doorbell, reason: "native_late_accept",
                                      bytes: nil, route: registration.route)
        }
        let owner = mailboxDoorbellOwner(surfaceId: surfaceId)
        Self.mailboxPushIOQueue.async {
            let found = Self.carriedInlineSources(ids: unknown, stateURL: stateURL, panelId: surfaceId,
                                                  preferredWorkspace: workspaceID)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    owner.workspace?.claimInlineMailbox(surfaceId: surfaceId, entries: entries,
                                                        sources: knownSources + found)
                }
            }
        }
    }

    /// A carried claim that waited for the agent's ownership, run again when
    /// ownership is confirmed (a relearn, a re-attach, a new route), buffered
    /// mail or not. The same Claude process may have reconnected its bridge
    /// meanwhile, so the claim follows the agent process, not the listener.
    private func retryCarriedMailboxClaim(surfaceId: UUID) {
        guard let pending = mailboxCarriedClaims[surfaceId] else { return }
        guard Date() < pending.until else { mailboxCarriedClaims.removeValue(forKey: surfaceId); return }
        guard let current = registeredNativeMailbox(surfaceId: surfaceId), current.route == .claudeInbox,
              current.agentPID == pending.registration.agentPID,
              current.processStart == pending.registration.processStart else { return }
        claimCarriedInlineMailbox(registration: current, ids: pending.ids)
    }

    /// True while a carried claim waits for the agent's ownership (tests, diagnostics).
    func hasPendingCarriedMailboxClaim(surfaceId: UUID) -> Bool {
        mailboxCarriedClaims[surfaceId] != nil
    }

    /// Where carried ids the in-memory buffer does not know are still unread:
    /// this panel's inbox in this workspace first, then in any other, since a
    /// moved panel keeps its mail in the inbox it arrived in. Off-main.
    nonisolated static func carriedInlineSources(ids: [String], stateURL: URL, panelId: UUID,
                                                 preferredWorkspace: UUID,
                                                 fileManager: FileManager = .default) -> [MailboxInlineBatch.Source] {
        guard !ids.isEmpty else { return [] }
        var workspaces = [preferredWorkspace]
        let root = stateURL.appendingPathComponent(MailboxLayout.workspacesDirectoryName, isDirectory: true)
        if let names = try? fileManager.contentsOfDirectory(atPath: root.path) {
            workspaces += names.compactMap(UUID.init(uuidString:)).filter { $0 != preferredWorkspace }.sorted { $0.uuidString < $1.uuidString }
        }
        var remaining = ids
        var sources: [MailboxInlineBatch.Source] = []
        for workspace in workspaces where !remaining.isEmpty {
            let inbox = MailboxLayout.inboxURL(state: stateURL, workspaceId: workspace, panelId: panelId)
            let here = remaining.filter {
                fileManager.fileExists(atPath: inbox.appendingPathComponent(MailboxLayout.envelopeFilename(id: $0)).path)
            }
            sources += here.map { MailboxInlineBatch.Source(id: $0, inbox: inbox) }
            remaining.removeAll { here.contains($0) }
        }
        return sources
    }

    /// The final typed-delivery identity read uses a lock-backed projection so
    /// both the initial send and Return revalidation stay nonblocking on main.
    private func openCodeIdentityAllowsTypedMailbox(surfaceId: UUID) -> Bool {
        guard surfaceActivityTerminalKind(panelId: surfaceId) == "opencode" else { return true }
        return !MailboxNativeDoorbell.blocksTypedForOpenCodeTUI(
            snapshot: ConversationStorePanelRefCache.shared.snapshot(surfaceId: surfaceId)
        )
    }

    /// Type the invitation once the paste can start. A refusal before that
    /// leaves the idle period and the cap unused, and looks again while the
    /// prompt is still open. Does not activate the app or change focus.
    private func typeMailboxDoorbell(
        surfaceId: UUID,
        terminalPanel: TerminalPanel,
        queued: [MailboxStdinBuffer.Entry]
    ) {
        guard !queued.isEmpty else {
            mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
            return
        }
        let input = mailboxDoorbellInput(
            surfaceId: surfaceId,
            terminalPanel: terminalPanel,
            capturePrompt: true
        )
        let deliveryGate = mailboxDeliveryGate(surfaceId: surfaceId, terminalPanel: terminalPanel)
        let decision = MailboxStdinDelivery.typedDecision(state: mailboxStdinState,
            surfaceId: surfaceId, gate: deliveryGate, input: input)
        guard decision == .ring else {
            mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
            // C11-748: c11's own line, drawn since the look that chose to ring, is not the operator's draft.
            // It holds as stranded, and the next look reads it.
            let ownLine = decision == .skip(reason: "draft") && input.prompt == .draft
                && mailboxDoorbellComposerIsInvitation(terminalPanel: terminalPanel)
            let plan = mailboxDoorbellPlan(decision: decision, surfaceId: surfaceId,
                epoch: input.epoch, busyExhausted: input.prompt == nil, strandedDoorbell: ownLine)
            if ownLine {
                logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: queued, outcome: .doorbellSkipped,
                    reason: MailboxHoldNotice.loggedSkipReason(decisionReason: "draft", relook: plan.relook))
            } else {
                logMailboxDoorbellEffect(surfaceId: surfaceId, entries: queued, effect: plan.arrival)
            }
            logMailboxDoorbellRelook(queued, plan: plan, surfaceId: surfaceId)
            scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
            if decision == .skip(reason: "input_transaction") {
                scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: MailboxDoorbellSequence.shortRecheck)
            } else if let heldUntil = MailboxStdinDelivery.heldUntil(state: mailboxStdinState,
                        surfaceId: surfaceId, gate: deliveryGate) {
                scheduleMailboxDoorbellDecayRecheck(surfaceId: surfaceId, deadline: heldUntil)
            }
            return
        }
        // C11H-304: a terminal with no screen is typed through hc (`beginHCHeadlessMailboxDoorbell`).
        let headless = mailboxDoorbellIsHeadless(terminalPanel)
        let hasSurface = terminalPanel.surface.surface != nil || headless
        let transactionActive = terminalPanel.surface.isInputTransactionActive
        let began = hasSurface && !transactionActive && FeedAnswerInFlight.begin(panelID: surfaceId)
        let start = MailboxDoorbellSequence.start(
            hasSurface: hasSurface,
            inputTransactionActive: transactionActive,
            feedAnswerBegan: began
        )
        let attemptAt = Date()
        let priorCharge = mailboxStdinState.doorbell.ledger(for: surfaceId)
        mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
            MailboxDoorbellSequence.apply(start: start, ledger: &ledger, now: attemptAt, epoch: input.epoch)
        }
        let native = terminalPanel.surface.surface
        guard case .type = start, headless || native != nil else {
            if began { FeedAnswerInFlight.end(panelID: surfaceId) }
            logMailboxDoorbellEntries(queued, outcome: .doorbellFailed, reason: "unavailable")
            let gate = mailboxDeliveryGate(surfaceId: surfaceId, terminalPanel: terminalPanel)
            if mailboxPromptGate(surfaceId: surfaceId, gate: gate) != .closed {
                scheduleMailboxDoorbellRecheck(
                    surfaceId: surfaceId,
                    after: MailboxDoorbellSequence.shortRecheck
                )
            }
            return
        }
        guard openCodeIdentityAllowsTypedMailbox(surfaceId: surfaceId) else {
            if began { FeedAnswerInFlight.end(panelID: surfaceId) }
            mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
            mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                if ledger.rungEpoch == input.epoch { ledger.rungEpoch = nil }
            }
            logMailboxDoorbellEntries(queued, outcome: .doorbellFailed, reason: "opencode_identity_unbound")
            return
        }
        for entry in queued {
            mailboxDoorbellLastReason[entry.id] = "started"
        }
        logMailboxDoorbellEntries(
            queued,
            outcome: .doorbell,
            reason: "started",
            bytes: MailboxDoorbell.text.utf8.count
        )
        let operatorInputAt = terminalPanel.surface.lastOperatorInputAt
        let lifetime = terminalPanel.surface.nativeSurfaceLifetimeID
        let surfaceObject = terminalPanel.surface
        guard !headless, let native else {
            beginHCHeadlessMailboxDoorbell(surfaceId: surfaceId, terminalSurface: surfaceObject,
                epoch: input.epoch, attempted: queued,
                charge: .init(at: attemptAt, priorRungEpoch: priorCharge.rungEpoch, priorRungAt: priorCharge.rungAt))
            return
        }
        if surfaceObject.usesPersistentHCInput {
            beginHCMailboxDoorbell(surfaceId: surfaceId, terminalSurface: surfaceObject,
                nativeSurface: native, surfaceLifetimeID: lifetime, operatorInputAt: operatorInputAt,
                attempted: queued, strandedEpoch: nil,
                charge: .init(at: attemptAt, priorRungEpoch: priorCharge.rungEpoch, priorRungAt: priorCharge.rungAt))
            return
        }
        // The gate runs on main inside the paste-settle delay. Do not wait on
        // it: `wait` from main would deadlock the terminal.
        let owner = mailboxDoorbellOwner(surfaceId: surfaceId)
        let gate = FailClosedCommitGate<FeedAnswerSubmitOutcome> {
            MainActor.assumeIsolated {
                guard let workspace = owner.workspace else {
                    FeedAnswerInFlight.end(panelID: surfaceId)
                    return .targetLost
                }
                return workspace.completeMailboxDoorbell(
                    surfaceId: surfaceId,
                    terminalSurface: surfaceObject,
                    nativeSurface: native,
                    surfaceLifetimeID: lifetime,
                    operatorInputAt: operatorInputAt,
                    attempted: queued
                )
            }
        }
        _ = TerminalController.shared.deliverSocketSendText(
            MailboxDoorbell.text,
            submit: true,
            terminalSurface: terminalPanel.surface,
            surface: native,
            feedAnswerGate: gate
        )
        // The transaction body runs immediately. If it returned without
        // scheduling the gate, the attempt would stay in flight forever.
        if !terminalPanel.surface.isInputTransactionActive,
           mailboxStdinState.doorbell.ledger(for: surfaceId).inFlight {
            mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
            FeedAnswerInFlight.end(panelID: surfaceId)
            logMailboxDoorbellEntries(queued, outcome: .doorbellFailed, reason: "unavailable")
            scheduleMailboxDoorbellRecheck(
                surfaceId: surfaceId,
                after: MailboxDoorbellSequence.shortRecheck
            )
        }
    }

    /// A refused Return left the doorbell line in the composer. Press Return
    /// on it, with the same pre-Return checks; nothing is retyped. A pressed
    /// Return counts toward the rate cap. One refused before the key typed
    /// nothing, does not count, and looks again on the held series. A gate that closed
    /// during the inbox check waits for the next prompt edge.
    private func submitStrandedMailboxDoorbell(
        surfaceId: UUID,
        terminalPanel: TerminalPanel,
        epoch: String,
        look: MailboxStrandedLineLook? = nil
    ) {
        onMailboxStrandedReturnForTesting?(surfaceId)
        mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
            ledger.reserve()
        }
        // The operator's stamps as the look read them: input that lands before the Return's write refuses it.
        let operatorInputAt: Date?
        if let look { operatorInputAt = look.operatorInputAt } else { operatorInputAt = terminalPanel.surface.lastOperatorInputAt }
        pruneMailboxDoorbellQueue(surfaceId: surfaceId) { workspace, live in
            let holdStranded = {
                guard !live.isEmpty else { return }
                let plan = workspace.mailboxDoorbellPlan(
                    decision: .skip(reason: "draft"),
                    surfaceId: surfaceId,
                    epoch: epoch,
                    busyExhausted: false,
                    strandedDoorbell: true
                )
                workspace.logMailboxDoorbellRelook(live, plan: plan, surfaceId: surfaceId)
                workspace.scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
            }
            guard !live.isEmpty,
                  let panel = workspace.panels[surfaceId] as? TerminalPanel,
                  panel === terminalPanel,
                  let native = panel.surface.surface,
                  !panel.surface.isInputTransactionActive else {
                workspace.mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
                workspace.logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: live, outcome: .doorbellSkipped, reason: "input_unavailable")
                holdStranded()
                return
            }
            let gate = workspace.mailboxDeliveryGate(surfaceId: surfaceId, terminalPanel: panel)
            guard workspace.mailboxPromptGate(surfaceId: surfaceId, gate: gate) != .closed else {
                workspace.mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
                workspace.logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: live, outcome: .doorbellSkipped,
                    reason: MailboxStdinDelivery.closedGateReason(state: workspace.mailboxStdinState, surfaceId: surfaceId, gate: gate))
                if let heldUntil = MailboxStdinDelivery.heldUntil(
                    state: workspace.mailboxStdinState,
                    surfaceId: surfaceId,
                    gate: gate
                ) {
                    workspace.scheduleMailboxDoorbellDecayRecheck(surfaceId: surfaceId, deadline: heldUntil)
                }
                return
            }
            guard FeedAnswerInFlight.begin(panelID: surfaceId) else {
                workspace.mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
                workspace.logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: live, outcome: .doorbellSkipped, reason: "input_transaction")
                holdStranded()
                return
            }
            if panel.surface.usesPersistentHCInput {
                workspace.beginHCMailboxDoorbell(surfaceId: surfaceId, terminalSurface: panel.surface,
                    nativeSurface: native, surfaceLifetimeID: panel.surface.nativeSurfaceLifetimeID,
                    operatorInputAt: operatorInputAt, attempted: live, strandedEpoch: epoch,
                    strandedLook: look)
                return
            }
            let outcome = workspace.completeMailboxDoorbell(
                surfaceId: surfaceId,
                terminalSurface: panel.surface,
                nativeSurface: native,
                surfaceLifetimeID: panel.surface.nativeSurfaceLifetimeID,
                operatorInputAt: operatorInputAt,
                attempted: live,
                rearmOnFailure: false,
                submittedReason: "stranded_return",
                strandedLook: look
            )
            // `.submitUnconfirmed` may have pressed the key without a
            // confirmed handoff. Count it: the cap errs toward holding.
            switch outcome {
            case .submitted:
                workspace.mailboxDoorbellDeferTokens.removeValue(forKey: surfaceId)
            case .submitUnconfirmed:
                // C11-748: pressed and not confirmed taken: one more toward the limit.
                workspace.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                    ledger.recordStrandedReturnNotTaken(at: Date(), epoch: epoch)
                }
                holdStranded()
                return
            case .targetLost, .pastedNotSubmitted:
                holdStranded()
                return
            }
            workspace.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                ledger.recordStrandedReturn(at: Date(), epoch: epoch)
            }
        }
    }

    /// C11H-304, C11H-306: the ring for a terminal with no screen, on #311's confirmed headless path. Before the
    /// text, a fresh read of hc's paint must show an empty composer or a dim suggestion. The line goes through hc
    /// without its Return; after the typed burst's settle delay a fresh read must show exactly the doorbell line,
    /// and only then is the Return written, on its own. Both reads and both writes need the panel still headless,
    /// the agent in front and idle by hc, and no journal turn open or settling. The read sits between the two
    /// writes because every RPC on the connection waits behind an input write held at its Return check: a read
    /// inside that check could never be sent (the guest run found the 2 s attach timeout). The mail is delivered
    /// only on the agent's own evidence of a turn (hc's status or the journal). Otherwise the line is held as
    /// stranded with why, and is not typed again in this idle period.
    @discardableResult
    private func beginHCHeadlessMailboxDoorbell(surfaceId: UUID, terminalSurface: TerminalSurface, epoch: String,
                                                attempted: [MailboxStdinBuffer.Entry],
                                                charge: MailboxHeadlessAttemptCharge?,
                                                strandedReturn: Bool = false,
                                                strandedLook: MailboxStrandedLineLook? = nil) -> Task<Void, Never> {
        Task { @MainActor [weak self, weak terminalSurface] in
            guard let self else { FeedAnswerInFlight.end(panelID: surfaceId); return }
            defer {
                self.mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
                FeedAnswerInFlight.end(panelID: surfaceId)
            }
            // Every way out after the `started` row writes one, so `mailbox status` never sits at delivering.
            guard let terminalSurface else {
                self.logMailboxDoorbellEntries(attempted, outcome: .doorbellSkipped, reason: "target_gone")
                return
            }
            let panel: @MainActor () -> TerminalPanel? = { [weak self, weak terminalSurface] in
                guard let self, let terminalSurface, let panel = self.panels[surfaceId] as? TerminalPanel,
                      panel.surface === terminalSurface, self.openCodeIdentityAllowsTypedMailbox(surfaceId: surfaceId) else {
                    return nil
                }
                return panel
            }
            // The screen-free facts: still this panel with no screen, the agent in front and at its prompt by hc,
            // no journal turn open or settling.
            let stillEligible: @MainActor () -> Bool = { [weak self] in
                guard let self, let current = panel(), self.mailboxDoorbellIsHeadless(current) else { return false }
                let record = self.mailboxHeadlessRecord(current)
                let reachable = record.map { $0.machineAvailability == .local || $0.machineAvailability == .connected } ?? false
                guard reachable, HCHeadless.promptReadiness(record) == .ready else { return false }
                let snapshot = self.mailboxJournalSnapshot(surfaceId)
                return self.mailboxAgentOwnsTerminal(surfaceId: surfaceId)
                    && !MailboxStdinDelivery.journalTurnOpen(snapshot)
                    && !MailboxStdinDelivery.journalInterruptionSettling(snapshot, now: Date())
            }
            // C11H-306: a fresh read of hc's paint, judged with the facts on both sides of it.
            let readNow: @Sendable () async -> HCComposerObservation? = { [weak self] in
                guard let self, await MainActor.run(body: { stillEligible() }),
                      let read = await self.readMailboxHeadlessComposer(surfaceId: surfaceId),
                      await MainActor.run(body: { stillEligible() }) else { return nil }
                return read
            }
            // What the read before the text saw, to name the hold when it refuses the text.
            let preText = HCComposerObservationBox()
            let eligible: @Sendable () async -> Bool = { [weak self] in
                guard let self, await MainActor.run(body: { stillEligible() }),
                      let read = await self.readMailboxHeadlessComposer(surfaceId: surfaceId) else { return false }
                preText.set(read)
                guard await MainActor.run(body: { stillEligible() }) else { return false }
                return MailboxHeadlessPrompt.admitsText(read)
            }
            // Between the writes: the agent echoes the line a moment after it lands; look a few times.
            let lineInComposer: @Sendable () async -> Bool = {
                for attempt in 0..<MailboxHeadlessPrompt.returnReadAttempts {
                    if attempt > 0 { try? await Task.sleep(nanoseconds: MailboxHeadlessPrompt.returnReadGapNanoseconds) }
                    guard let read = await readNow() else { return false }
                    if MailboxHeadlessPrompt.admitsReturn(read) { return true }
                    // Anything but the line still landing (typed text that is not it, a dialog) is a no at once.
                    guard read.state == .draft || read.state == .empty || read.state == .suggestion,
                          FeedAnswerComposerCheck.compare(state: read.state, composer: read.composer,
                                                          expected: MailboxDoorbell.text) == .notVisible else {
                        return false
                    }
                }
                return false
            }
            // hc's record and the journal: with no screen, only the agent's turn can confirm the Return.
            let facts: @MainActor () -> SendSubmitConfirmation.Facts? = { [weak self] in
                guard let self, let current = panel() else { return nil }
                let journal = self.mailboxJournalSnapshot(surfaceId).flatMap { $0.isHistorical ? nil : $0 }
                let record = self.mailboxHeadlessRecord(current)
                return SendSubmitConfirmation.Facts(hcStatus: record?.status, hcStatusMs: record?.statusTimestampMilliseconds,
                    hcTurn: record?.turn, journalPhase: journal?.phase, journalSinceMs: journal?.sinceMs,
                    journalTurnID: journal?.turnID)
            }
            guard let baseline = facts() else {
                self.logMailboxDoorbellEntries(attempted, outcome: .doorbellSkipped, reason: "target_gone")
                return
            }
            // C11-748: the Return of a line already in the composer also needs the panel as the look read it: no
            // operator key or input since, and no other writer's write.
            let asLooked: @MainActor () -> Bool = { [weak self] in
                guard let look = strandedLook else { return true }
                guard let self, let current = panel() else { return false }
                return current.surface.lastOperatorKeyAt == look.operatorKeyAt
                    && current.surface.lastOperatorInputAt == look.operatorInputAt
                    && (look.othersCount == nil || self.mailboxOthersCount(current) == look.othersCount)
            }
            let stillEligibleNow: @Sendable () async -> Bool = {
                await MainActor.run(body: { stillEligible() && asLooked() })
            }
            let textOutcome: HCInputOutcome
            if strandedReturn {
                // c11's own line already sits in the composer (a stranded ring): only its Return is owed.
                textOutcome = .written(HCWriteReceipt(operationID: UUID(), attachmentGeneration: 0,
                    bodyBytesWritten: MailboxDoorbell.text.utf8.count, returnWritten: false))
            } else {
                // C11-748: other writers' input and the operator's stamps as they stand before the line, for
                // the looks that follow.
                if let current = panel() {
                    let others = self.mailboxOthersCount(current)
                    let stamps = MailboxDoorbell.Ledger.LineStamps(keyAt: current.surface.lastOperatorKeyAt,
                                                                   inputAt: current.surface.lastOperatorInputAt)
                    self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                        ledger.othersNote = others.map { .init(count: $0, movedAt: nil) }
                        ledger.lineStamps = stamps
                    }
                }
                textOutcome = await terminalSurface.submitHCInput(MailboxDoorbell.text, submit: false, source: .mailbox,
                                                                  eligibility: eligible)
            }
            var lineRead = false
            var returnOutcome: HCInputOutcome?
            var strandedReturnWritten = false
            if !strandedReturn, case .written(let receipt) = textOutcome, receipt.bodyBytesWritten > 0 {
                // C11-748: this ring's own line is out; what was counted against an older one ends.
                self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0.noteFreshLineWritten() }
            }
            if case .written(let receipt) = textOutcome, receipt.bodyBytesWritten > 0 {
                // The burst the agent must see end before a Return is a submit, as the encoder waits it out for a
                // line written with its Return.
                if !strandedReturn { try? await Task.sleep(nanoseconds: MailboxHeadlessPrompt.returnSettleNanoseconds()) }
                lineRead = await lineInComposer()
                if lineRead {
                    returnOutcome = await terminalSurface.submitHCInput("", submit: true, source: .mailbox,
                                                                        eligibility: stillEligibleNow)
                    if strandedReturn, case .written(let sent)? = returnOutcome, sent.returnWritten {
                        // A Return on a stranded line counts toward the cap like a ring.
                        self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) {
                            $0.recordStrandedReturn(at: Date(), epoch: epoch)
                        }
                        strandedReturnWritten = true
                    }
                }
            }
            guard panel() != nil else {
                self.logMailboxDoorbellEntries(attempted, outcome: .doorbellFailed, reason: "target_lost")
                return
            }
            let returnAt = Date()
            var verdict: SendSubmitConfirmation.Verdict?
            if case .written(let receipt)? = returnOutcome, receipt.returnWritten {
                verdict = await SendSubmitConfirmation.waitOnMain(baseline: baseline,
                    deadline: returnAt.addingTimeInterval(SendSubmitConfirmation.waitSeconds)) { facts() }
                guard panel() != nil else {
                    self.logMailboxDoorbellEntries(attempted, outcome: .doorbellFailed, reason: "target_lost")
                    return
                }
            }
            // The last read was taken before this ring's own writes: the next look reads afresh.
            self.mailboxHeadlessComposerReads.removeValue(forKey: surfaceId)
            switch MailboxHeadlessPrompt.result(text: textOutcome, lineRead: lineRead, returnOutcome: returnOutcome,
                                                verdict: verdict) {
            case .delivered:
                self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                    ledger.strandedPending = false
                    ledger.headlessStrandedEpoch = nil
                }
                self.recordMailboxDoorbellSubmitted(surfaceId: surfaceId, attempted: attempted,
                                                    reason: strandedReturn ? "stranded_return" : "submitted",
                                                    via: .hcInput, at: returnAt)
                self.noteRemoteCodexTurnStart(surfaceId: surfaceId, at: returnAt)
            case .stranded(let why):
                // The line may sit in the composer: the next read decides, and nothing types over it meanwhile.
                self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                    ledger.strandedPending = true
                    ledger.headlessStrandedEpoch = epoch
                    // C11-748: a Return pressed on the line already there, and not taken: one more toward the limit.
                    if strandedReturnWritten { ledger.strandedReturnsNotTaken += 1 }
                }
                self.logMailboxDoorbellEntries(attempted, outcome: .doorbellSkipped, reason: "stranded", why: why)
                let plan = self.mailboxDoorbellPlan(decision: .skip(reason: "stranded"), surfaceId: surfaceId,
                    epoch: epoch, busyExhausted: false, strandedDoorbell: false)
                self.logMailboxDoorbellRelook(attempted, plan: plan, surfaceId: surfaceId)
                self.scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
            case .failed(let reason):
                // C11H-306: zero bytes reached the agent. The attempt gives back its idle period, the row names the
                // hold the read before the text found (`draft`, `dialog`, or `composer_unread` with its why), and the
                // held series looks again (5, 15, 30, then every 60 s): no turn edge may ever come.
                let hold = MailboxHeadlessPrompt.heldReason(afterRefusedRead: preText.value)
                if let hold {
                    self.logMailboxDoorbellEntries(attempted, outcome: .doorbellSkipped, reason: hold.reason, why: hold.why)
                } else {
                    self.logMailboxDoorbellEntries(attempted, outcome: .doorbellFailed, reason: reason)
                }
                self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                    if let charge {
                        if hold != nil {
                            // The read held the text, as a look would have: its place under the cap comes back too.
                            ledger.refundAttempt(at: charge.at, epoch: epoch, priorRungEpoch: charge.priorRungEpoch,
                                                 priorRungAt: charge.priorRungAt)
                        } else {
                            // C11H-327: the read admitted the text and the input refused it (a latched input fault,
                            // no attachment). That can persist, so the attempt stays under the cap.
                            ledger.refundIdlePeriod(at: charge.at, epoch: epoch, priorRungEpoch: charge.priorRungEpoch,
                                                    priorRungAt: charge.priorRungAt)
                        }
                    }
                    // C11H-327: the ring decision ended the held series; a ring that typed nothing continues it.
                    ledger.draftWatch = ledger.seriesBeforeRing
                }
                let plan = self.mailboxDoorbellPlan(decision: .skip(reason: hold?.reason ?? MailboxHeadlessHold.unread),
                    surfaceId: surfaceId, epoch: epoch, busyExhausted: false, strandedDoorbell: false)
                self.logMailboxDoorbellRelook(attempted, plan: plan, surfaceId: surfaceId)
                self.scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
            }
        }
    }

    /// C11H-306: the bare Return on c11's own doorbell line, read back exactly in a headless composer: the ring's
    /// own tail (a fresh read showing exactly the line, then a Return behind the screen-free checks), delivered only
    /// on the agent's turn.
    private func submitHeadlessStrandedReturn(surfaceId: UUID, terminalPanel: TerminalPanel, epoch: String,
                                              look: MailboxStrandedLineLook? = nil) {
        mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0.reserve() }
        pruneMailboxDoorbellQueue(surfaceId: surfaceId) { workspace, live in
            guard !live.isEmpty, let panel = workspace.panels[surfaceId] as? TerminalPanel, panel === terminalPanel,
                  workspace.mailboxDoorbellIsHeadless(panel), FeedAnswerInFlight.begin(panelID: surfaceId) else {
                workspace.mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
                return
            }
            workspace.beginHCHeadlessMailboxDoorbell(surfaceId: surfaceId, terminalSurface: panel.surface, epoch: epoch,
                attempted: live, charge: nil, strandedReturn: true, strandedLook: look)
        }
    }

    /// C11H-304 test seam: one headless ring of the panel's queued mail, as `typeMailboxDoorbell` starts it,
    /// awaited to its end.
    func ringHeadlessMailboxDoorbellForTesting(surfaceId: UUID) async {
        guard let panel = panels[surfaceId] as? TerminalPanel else { return }
        let epoch = mailboxStdinState.buffer.ringEpoch(surfaceId: surfaceId)
        let at = Date()
        let prior = mailboxStdinState.doorbell.ledger(for: surfaceId)
        mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0.beginAttempt(at: at, epoch: epoch) }
        _ = FeedAnswerInFlight.begin(panelID: surfaceId)  // as `typeMailboxDoorbell` holds it for the whole ring
        await beginHCHeadlessMailboxDoorbell(surfaceId: surfaceId, terminalSurface: panel.surface, epoch: epoch,
            attempted: mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId),
            charge: .init(at: at, priorRungEpoch: prior.rungEpoch, priorRungAt: prior.rungAt)).value
    }

    /// Test seam: the doorbell's memory for one panel.
    func mailboxDoorbellLedgerForTesting(surfaceId: UUID) -> MailboxDoorbell.Ledger {
        mailboxStdinState.doorbell.ledger(for: surfaceId)
    }

    /// C11-748 test seam: leaves the panel as a fresh ring on an hc terminal does when its line went out and
    /// the check before its Return ran out of looks without seeing it, then runs what that ring runs next
    /// (`awaitWithheldDoorbellLine`). Everything after it is the production path; no terminal is typed into.
    func endMailboxDoorbellRingUnseenForTesting(surfaceId: UUID) {
        guard let panel = panels[surfaceId] as? TerminalPanel else { return }
        let epoch = mailboxStdinState.buffer.ringEpoch(surfaceId: surfaceId)
        let others = mailboxOthersCount(panel)
        let stamps = MailboxDoorbell.Ledger.LineStamps(keyAt: panel.surface.lastOperatorKeyAt,
                                                       inputAt: panel.surface.lastOperatorInputAt)
        mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
            ledger.beginAttempt(at: Date(), epoch: epoch)
            ledger.endAttempt()
            ledger.noteFreshLineWritten()
            ledger.withheldLine = true
            ledger.othersNote = others.map { .init(count: $0, movedAt: nil) }
            ledger.lineStamps = stamps
        }
        awaitWithheldDoorbellLine(surfaceId: surfaceId, attempted: mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId))
    }

    /// Recheck the prompt, then submit with the feed-answer Return. The queue
    /// stays either way. A failed submit is logged and not retyped over a
    /// line that is still in the composer. This does not lower the agent's flag.
    /// `rearmOnFailure` is false when the caller schedules its own next look;
    /// its repeated failure reasons are logged once per envelope.
    private func beginHCMailboxDoorbell(
        surfaceId: UUID, terminalSurface: TerminalSurface, nativeSurface: ghostty_surface_t,
        surfaceLifetimeID: UUID, operatorInputAt: Date?, attempted: [MailboxStdinBuffer.Entry],
        strandedEpoch: String?, charge: MailboxHeadlessAttemptCharge? = nil,
        strandedLook: MailboxStrandedLineLook? = nil
    ) {
        Task { @MainActor [weak self, weak terminalSurface] in
            guard let self else { FeedAnswerInFlight.end(panelID: surfaceId); return }
            defer {
                self.mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
                FeedAnswerInFlight.end(panelID: surfaceId)
                MailboxDoorbellRing.settled(surfaceId)
            }
            guard let terminalSurface else {
                self.logMailboxDoorbellEntries(attempted, outcome: .doorbellSkipped, reason: "target_gone")
                return
            }
            // C11-710: the operator's stamps before any byte, for the looks before the Return and the look
            // that undoes a withheld line.
            // C11-748: for the Return of a line already in the composer, the stamps are the ones the look read,
            // so a key that landed between that look and this write refuses the Return.
            let operatorKeyAt: Date?
            if let strandedLook { operatorKeyAt = strandedLook.operatorKeyAt } else { operatorKeyAt = terminalSurface.lastOperatorKeyAt }
            let freshRing = strandedEpoch == nil
            // C11-722: other writers' input, as it stood before c11's line. The session is the one the line is
            // typed into: a terminal that ended and was replaced meanwhile is another session, and nothing
            // here types into it. Counted once it has put bytes out, in flight while it is at the port, and
            // waiting while it queues for the port: its text may not be on screen yet, so no look at the
            // composer can see it. A key transaction is another writer too, and a panel c11 cannot count for
            // is not c11's to type into. `duringOwnWrite`: asked from inside c11's own write, which holds the
            // port, so nothing else is at it and what queues behind goes out after c11's bytes.
            // C11-748: the Return of a line already in the composer is held to the same rule, counted from the
            // look that read exactly the line (`strandedLook`); a panel c11 cannot count for keeps the checks it
            // had before the count existed.
            let session = terminalSurface.hcSession
            let policy = session?.disconnectedInput
            let othersBefore = freshRing ? policy?.writesByOthers : strandedLook?.othersCount
            let countsOthers = freshRing || othersBefore != nil
            let othersWrote: @MainActor (_ duringOwnWrite: Bool) -> Bool = { [weak terminalSurface, weak policy, weak session] duringOwnWrite in
                guard let terminalSurface, let policy, let session, terminalSurface.hcSession === session else { return true }
                // A line already in the composer is judged on the count its look read, socket keys included.
                let countedNow = freshRing ? policy.writesByOthers : (Self.mailboxOthersCount(terminalSurface) ?? policy.writesByOthers)
                return MailboxDoorbellRing.othersWrote(countedBefore: othersBefore, countedNow: countedNow,
                    inFlight: policy.hasSubmitInFlightByOthers, waiting: terminalSurface.hasHCInputWaiting,
                    keyTransaction: terminalSurface.isInputTransactionActive, duringOwnWrite: duringOwnWrite)
            }
            // C11H-298: the same panel, surface and agent. Operator input after the Return says nothing about
            // whether this Return was taken, so the confirmation's looks check only this.
            let sameTarget: @MainActor () -> Bool = { [weak self, weak terminalSurface] in
                guard let self, let terminalSurface,
                      let panel = self.panels[surfaceId] as? TerminalPanel else { return false }
                return panel.surface === terminalSurface
                    && terminalSurface.nativeSurfaceLifetimeID == surfaceLifetimeID
                    && terminalSurface.surface == nativeSurface
                    && self.openCodeIdentityAllowsTypedMailbox(surfaceId: surfaceId)
            }
            let current: @MainActor () -> Bool = { [weak terminalSurface] in
                sameTarget() && terminalSurface?.lastOperatorInputAt == operatorInputAt
            }
            // C11-710: why the check's last look said no. Logged when that no withholds the Return, since the
            // coordinator's own line says only that the prompt changed.
            let lastNo = MailboxDoorbellCheckNote()
            let guardPrompt: @MainActor (Bool, Bool) -> Bool = { [weak self, weak terminalSurface] needsComposer, duringOwnWrite in
                @MainActor func no(_ why: String) -> Bool { lastNo.why = why; return false }
                guard let self, sameTarget() else { return no("target_changed") }
                guard terminalSurface?.lastOperatorInputAt == operatorInputAt else { return no("operator_input") }
                if needsComposer {
                    // The Return of a line c11 typed. Text that followed the line may not be drawn yet, and
                    // this Return would submit it: a key or an unsubmitted send since the line (for a line
                    // already in the composer, since the look that read it), or another writer's input.
                    guard terminalSurface?.lastOperatorKeyAt == operatorKeyAt else { return no("operator_key") }
                    if countsOthers {
                        guard !othersWrote(duringOwnWrite) else { return no("other_writer") }
                    }
                }
                let harness = self.surfaceActivityTerminalKind(panelId: surfaceId)
                guard let region = TerminalController.shared.capturePromptInputRegion(surface: nativeSurface, harness: harness) else {
                    return no("read_busy")
                }
                let state = PromptInputClassifier.classify(region, harness: harness).state
                let snapshot = self.mailboxJournalSnapshot(surfaceId)
                guard self.mailboxAgentOwnsTerminal(surfaceId: surfaceId) else { return no("not_foreground") }
                // C11-751: a dialog that opened since the look that chose to ring. A definite no: the line is
                // not typed, and a line already out gets no Return.
                guard !MailboxStdinDelivery.journalAskOpen(snapshot) else { return no(MailboxDoorbell.dialogHold) }
                guard !MailboxStdinDelivery.journalTurnOpen(snapshot) else { return no("turn_open") }
                guard !MailboxStdinDelivery.journalInterruptionSettling(snapshot, now: Date()) else {
                    return no("interruption_settling")
                }
                // C11-712: the turn clock as it stands at this read. With the turn unknown, this same read must
                // show the agent idle: a working Claude Code or Codex keeps an empty composer on screen.
                if let panel = self.panels[surfaceId] as? TerminalPanel {
                    let gate = self.mailboxDeliveryGate(surfaceId: surfaceId, terminalPanel: panel)
                    switch self.mailboxPromptGate(surfaceId: surfaceId, gate: gate) {
                    case .open: break
                    case .closed: return no("turn_working")
                    case .unknown:
                        var idle = MailboxIdleScreen.verdict(region: region, harness: harness)
                        if let seam = self.mailboxDoorbellIdleScreenForTesting {
                            idle = seam(surfaceId) ?? .unread
                        } else if idle == .idle {
                            // The foot of the whole screen. A read that lost the terminal's lock to a redraw
                            // says nothing about the turn: it is a look worth taking again.
                            guard let screen = self.mailboxActiveScreenLines(nativeSurface) else { return no("read_busy") }
                            idle = MailboxIdleScreen.verdict(near: idle, screen: screen)
                        }
                        guard idle == .idle else { return no(MailboxIdleScreen.hold) }
                    }
                }
                guard needsComposer else {
                    return FeedAnswerPromptCommit.admits(state) ? true : no(FeedAnswerPromptCommit.refusalReason(state))
                }
                let composer = state == .draft ? PromptInputClassifier.composerText(region, harness: harness) : nil
                guard MailboxDoorbellSequence.preReturn(rowIsCurrent: true, operatorInputUnchanged: true,
                    agentOwnsTerminal: true, captured: true, prompt: state, composer: composer,
                    journalTurnOpen: false, journalInterruptionSettling: false) == nil else {
                    // A composer that is empty or holds the start of the line is a line still being drawn.
                    if FeedAnswerComposerCheck.compare(state: state, composer: composer,
                                                       expected: MailboxDoorbell.text) == .notVisible {
                        return no("line_not_shown")
                    }
                    switch state {
                    case .dialog: return no("dialog")
                    case .unknown, .unavailable: return no("screen_unread")
                    case .draft, .empty, .suggestion: return no("composer_changed")
                    }
                }
                return true
            }
            // C11H-298: the facts the Return is judged against. The guards admit only an empty composer for a
            // fresh ring and the doorbell line for a stranded one.
            let confirmationFacts: @MainActor () -> SendSubmitConfirmation.Facts = { [weak self, weak terminalSurface] in
                let journal = self?.mailboxJournalSnapshot(surfaceId).flatMap { $0.isHistorical ? nil : $0 }
                let record = terminalSurface?.hcLiveRecord
                return SendSubmitConfirmation.Facts(hcStatus: record?.status, hcStatusMs: record?.statusTimestampMilliseconds,
                    hcTurn: record?.turn, journalPhase: journal?.phase, journalSinceMs: journal?.sinceMs,
                    journalTurnID: journal?.turnID)
            }
            var baseline = confirmationFacts()
            baseline.prompt = strandedEpoch == nil ? .empty : .draft
            // C11-710: a line is going out. Marked before the write, so a panel that moves to another workspace
            // while the write waits carries the mark with its ledger; settled once the ring has ended.
            let markedBefore = self.mailboxStdinState.doorbell.ledger(for: surfaceId).withheldLine
            let lineOthers = Self.mailboxOthersCount(terminalSurface)
            // C11-713: the line and its Return are two writes with the check between them
            // (`MailboxDoorbellRing`), so a check that says no cuts no write and pauses nothing.
            if freshRing {
                self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                    ledger.withheldLine = true
                    // C11-748: other writers' input and the operator's stamps as they stand before the line,
                    // for the looks that follow.
                    ledger.othersNote = lineOthers.map { .init(count: $0, movedAt: nil) }
                    ledger.lineStamps = .init(keyAt: operatorKeyAt, inputAt: operatorInputAt)
                }
            }
            #if DEBUG
            // A guest forces a withheld Return on a fresh ring (`debug.mailbox.refuse_return_check`).
            let forced: @MainActor () -> Bool = {
                guard MailboxDoorbellDebugRefusal.shared.refuses(panelID: surfaceId) else { return false }
                lastNo.why = MailboxDoorbellDebugRefusal.shared.reason
                return true
            }
            #else
            let forced: @MainActor () -> Bool = { false }
            #endif
            let ring = await MailboxDoorbellRing.run(panelID: surfaceId, freshRing: freshRing, MailboxDoorbellRing.Effects(
                write: { [weak terminalSurface] write, needsComposer in
                    guard let terminalSurface else { return .refused(.unavailable) }
                    // The Return waits its turn at the port; the line, as before, does not.
                    return await terminalSurface.submitHCInput(write.text, submit: write.submit, source: .mailbox,
                        screenGuard: { _ in guardPrompt(needsComposer, true) },
                        waitSeconds: write.submit ? MailboxDoorbellRing.returnWaitSeconds : 0)
                },
                look: { guardPrompt(true, false) },
                lookAgain: { lastNo.worthAnotherLook },
                forcedRefusal: forced,
                settle: { try? await Task.sleep(nanoseconds: MailboxHeadlessPrompt.returnSettleNanoseconds()) }))
            let lineOutcome = ring.line
            let returnOutcome = ring.submit
            let returnWithheld = ring.returnWithheld
            #if DEBUG
            MailboxDoorbellDebugRefusal.shared.ringEnded(panelID: surfaceId)
            #endif
            // C11-710: a fresh ring whose line went out without its Return stays marked (`Ledger.withheldLine`):
            // the line may sit in the composer, drawn or not yet. A panel that moved away meanwhile took its
            // ledger, mark set, with it; nothing is recreated for it here.
            let stillHere = self.panels[surfaceId] != nil
            if stillHere {
                let marked = MailboxDoorbellSequence.withheldLineAfterRing(before: markedBefore,
                    freshRing: freshRing, line: lineOutcome, submit: returnOutcome)
                var freshLineOut = false
                if freshRing, case .written(let receipt)? = lineOutcome, receipt.bodyBytesWritten > 0 { freshLineOut = true }
                self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                    ledger.withheldLine = marked
                    // C11-748: this ring's own line is out; what was counted against an older one ends.
                    if freshLineOut { ledger.noteFreshLineWritten() }
                }
            }
            // The check's own no, or the panel's input refusing the Return for a reason of its own.
            var withheldCause = "prompt_changed"
            if returnWithheld {
                if case .refused(let reason)? = returnOutcome, reason != .guardRefused { withheldCause = "hc_input_" + reason.rawValue }
                MailboxDoorbellRecovery.logWithheld(panelID: surfaceId, cause: withheldCause,
                                                    check: withheldCause == "prompt_changed" ? lastNo.why : nil)
            }
            guard current() else {
                let same = sameTarget()
                self.logMailboxDoorbellEntries(attempted, outcome: .doorbellFailed,
                                               reason: same ? "operator_input" : "target_lost")
                // C11-748: the operator touched the panel during the ring, and c11's line may sit in the
                // composer with no Return. It is still looked at. A look presses Return only on exactly the
                // line and only once the operator's quiet window has passed since their newest key or click,
                // focused or not (`operatorSettle`); anything they typed holds as a draft.
                if same, stillHere {
                    // A Return that went out just before their input was pressed, taken or not.
                    var returnWritten = false
                    if case .written(let receipt)? = returnOutcome, receipt.returnWritten { returnWritten = true }
                    var relook = false
                    self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                        relook = MailboxDoorbellSequence.cutShortByOperator(ledger: &ledger, strandedEpoch: strandedEpoch,
                                                                            returnWritten: returnWritten, at: Date())
                    }
                    if relook {
                        self.scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: MailboxDoorbellSequence.shortRecheck)
                    }
                }
                return
            }
            if returnWithheld {
                // C11-710, C11-713: the line is in the composer and its Return was never written.
                if MailboxDoorbellRecovery.waitsForLine(cause: withheldCause, check: lastNo.why) {
                    // C11-748: the check never saw the line. There is nothing to clear, and the Return is
                    // still owed: the looks that follow read the composer and press it once the line shows.
                    self.awaitWithheldDoorbellLine(surfaceId: surfaceId, attempted: attempted)
                } else {
                    await self.recoverWithheldDoorbellLine(surfaceId: surfaceId, terminalSurface: terminalSurface,
                        operatorInputAt: operatorInputAt, operatorKeyAt: operatorKeyAt,
                        othersWrote: { othersWrote(false) }, attempted: attempted)
                }
                return
            }
            // What ended the ring: the Return's write when it was asked for, else the line's.
            switch returnOutcome ?? lineOutcome ?? .refused(.unavailable) {
            case .written(let receipt) where receipt.returnWritten:
                let returnAt = Date()
                // C11H-298: a written Return is not a taken line (a chooser can eat it). The mail is delivered
                // only on the agent's own evidence; otherwise the line is stranded and held, and the stranded
                // look presses Return on it later with every ring check.
                let verdict = await SendSubmitConfirmation.waitOnMain(baseline: baseline,
                    deadline: returnAt.addingTimeInterval(SendSubmitConfirmation.waitSeconds)) { [weak self] in
                    guard let self, sameTarget() else { return nil }
                    var now = confirmationFacts()
                    let harness = self.surfaceActivityTerminalKind(panelId: surfaceId)
                    if let region = TerminalController.shared.capturePromptInputRegion(surface: nativeSurface, harness: harness) {
                        now.prompt = PromptInputClassifier.classify(region, harness: harness).state
                    }
                    return now
                }
                guard sameTarget() else {
                    self.logMailboxDoorbellEntries(attempted, outcome: .doorbellFailed, reason: "target_lost")
                    return
                }
                if case .unconfirmed(let why) = verdict {
                    let epoch = strandedEpoch ?? self.mailboxStdinState.buffer.ringEpoch(surfaceId: surfaceId)
                    self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                        ledger.strandedPending = true
                        // A pressed Return counts toward the cap even unconfirmed: the cap errs toward holding.
                        // C11-748: and toward the limit of Returns the agent did not take.
                        if strandedEpoch != nil { ledger.recordStrandedReturnNotTaken(at: returnAt, epoch: epoch) }
                    }
                    // C11H-305: the row says why the line was not taken.
                    self.logMailboxDoorbellEntries(attempted, outcome: .doorbellSkipped, reason: "stranded", why: why)
                    // The stranded look backs off (5 s, 15, 30, then 60) like any held composer.
                    let plan = self.mailboxDoorbellPlan(decision: .skip(reason: "draft"), surfaceId: surfaceId,
                        epoch: epoch, busyExhausted: false, strandedDoorbell: true)
                    self.logMailboxDoorbellRelook(attempted, plan: plan, surfaceId: surfaceId)
                    self.scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
                    return
                }
                self.recordMailboxDoorbellSubmitted(surfaceId: surfaceId, attempted: attempted,
                    reason: strandedEpoch == nil ? "submitted" : "stranded_return", via: .hcInput, at: returnAt)
                self.noteRemoteCodexTurnStart(surfaceId: surfaceId, at: returnAt)
                if let epoch = strandedEpoch {
                    self.mailboxDoorbellDeferTokens.removeValue(forKey: surfaceId)
                    self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0.recordStrandedReturn(at: Date(), epoch: epoch) }
                }
            case .refused(.inputFault):
                // C11-710: the panel's input was paused between the decision and the write. Zero bytes. The pause
                // is the hold, and the mail looks again on the held series until it lifts.
                let epoch = strandedEpoch ?? self.mailboxStdinState.buffer.ringEpoch(surfaceId: surfaceId)
                // No byte reached the agent: the idle period comes back, so the look after the pause lifts can
                // ring. The attempt keeps its place under the cap (as C11H-327 does for a panel with no screen).
                if let charge {
                    self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) {
                        $0.refundIdlePeriod(at: charge.at, epoch: epoch, priorRungEpoch: charge.priorRungEpoch,
                                            priorRungAt: charge.priorRungAt)
                    }
                }
                self.logMailboxDoorbellEntries(attempted, outcome: .doorbellSkipped, reason: MailboxDoorbellRecovery.pausedHold)
                let plan = self.mailboxDoorbellPlan(decision: .skip(reason: MailboxDoorbellRecovery.pausedHold),
                    surfaceId: surfaceId, epoch: epoch, busyExhausted: false, strandedDoorbell: false)
                self.logMailboxDoorbellRelook(attempted, plan: plan, surfaceId: surfaceId)
                self.scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
            case .refused(.guardRefused) where freshRing && (lastNo.why == MailboxIdleScreen.hold
                || lastNo.why == "turn_working" || lastNo.why == MailboxDoorbell.dialogHold):
                // C11-712: between the decision and the write the agent started working, or its screen stopped
                // showing it idle with its turn still unknown. Zero bytes. The attempt gives back its idle
                // period and its place under the cap, as a look that held would have. No turn edge may ever
                // come, so the mail is looked at again: on the held series, or by the look that names the
                // closed gate and waits out its hold.
                let epoch = self.mailboxStdinState.buffer.ringEpoch(surfaceId: surfaceId)
                self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { ledger in
                    if let charge {
                        ledger.refundAttempt(at: charge.at, epoch: epoch, priorRungEpoch: charge.priorRungEpoch,
                                             priorRungAt: charge.priorRungAt)
                    }
                    ledger.draftWatch = ledger.seriesBeforeRing
                }
                // C11-751: a dialog the journal learned of between the decision and the write holds the same
                // way, under its own name.
                if let held = lastNo.why, held == MailboxIdleScreen.hold || held == MailboxDoorbell.dialogHold {
                    self.logMailboxDoorbellEntries(attempted, outcome: .doorbellSkipped, reason: held)
                    let plan = self.mailboxDoorbellPlan(decision: .skip(reason: held),
                        surfaceId: surfaceId, epoch: epoch, busyExhausted: false, strandedDoorbell: false)
                    self.logMailboxDoorbellRelook(attempted, plan: plan, surfaceId: surfaceId)
                    self.scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
                } else {
                    self.scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: MailboxDoorbellSequence.shortRecheck)
                }
            case .refused(let reason) where !freshRing:
                // C11-712: the Return of a line already in the composer, refused before any byte: the screen
                // stopped showing the agent idle with its turn unknown, a read was busy, or the panel's input
                // was. With the turn unknown no turn edge may ever come, so the line is looked at again on the
                // held series, as a stranded line is. One row per envelope for each reason.
                let hold = lastNo.why == MailboxIdleScreen.hold && reason == .guardRefused
                self.logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: attempted,
                    outcome: hold ? .doorbellSkipped : .doorbellFailed,
                    reason: hold ? MailboxIdleScreen.hold : "hc_input_" + reason.rawValue)
                if let epoch = strandedEpoch {
                    let plan = self.mailboxDoorbellPlan(decision: .skip(reason: hold ? MailboxIdleScreen.hold : "draft"),
                        surfaceId: surfaceId, epoch: epoch, busyExhausted: false, strandedDoorbell: true)
                    self.logMailboxDoorbellRelook(attempted, plan: plan, surfaceId: surfaceId)
                    self.scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
                }
            case .refused(let reason):
                self.logMailboxDoorbellEntries(attempted, outcome: .doorbellFailed, reason: "hc_input_" + reason.rawValue)
                // Zero bytes: a later prompt edge may make a new guarded attempt.
            case .uncertain, .written:
                self.logMailboxDoorbellEntries(attempted, outcome: .doorbellFailed, reason: "hc_input_uncertain")
                guard let epoch = strandedEpoch else {
                    // A fresh line whose write ended uncertain is never retyped, and nothing is scheduled for it.
                    self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0.strandedPending = false }
                    return
                }
                // C11-748: the Return of a line already in the composer, and its write ended uncertain. It
                // counts as pressed, and the line is looked at again as any stranded line is.
                self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) {
                    $0.recordStrandedReturnNotTaken(at: Date(), epoch: epoch)
                }
                let plan = self.mailboxDoorbellPlan(decision: .skip(reason: "draft"), surfaceId: surfaceId,
                    epoch: epoch, busyExhausted: false, strandedDoorbell: true)
                self.logMailboxDoorbellRelook(attempted, plan: plan, surfaceId: surfaceId)
                self.scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: plan.rearm)
            }
        }
    }

    /// C11-748: c11 typed its doorbell line whole, and the check before its Return ran out of looks without
    /// seeing it (`MailboxDoorbellRecovery.waitsForLine`). The line is on its way to the composer. Nothing is
    /// typed here: the mail holds as stranded, and the looks that follow (now, then the held series) press
    /// Return once one of them reads exactly the line at an idle prompt.
    private func awaitWithheldDoorbellLine(surfaceId: UUID, attempted: [MailboxStdinBuffer.Entry]) {
        mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0.strandedPending = true }
        logMailboxDoorbellEntries(attempted, outcome: .doorbellSkipped, reason: "stranded", why: "return_cut")
        MailboxDoorbellRecovery.logAwaited(panelID: surfaceId)
        scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: MailboxDoorbellSequence.shortRecheck)
    }

    /// C11-710, C11-713: c11 typed its doorbell line whole and its own check withheld the Return for a reason
    /// (`MailboxDoorbellRecovery.waitsForLine` is false). Nothing was cut and nothing is paused. Undo that line
    /// (`MailboxDoorbellRecovery`); nothing here presses Return, and the mail stays unread. A line still in the
    /// composer afterwards is read by the looks that follow, as any stranded line is (C11-748).
    private func recoverWithheldDoorbellLine(
        surfaceId: UUID, terminalSurface: TerminalSurface, operatorInputAt: Date?, operatorKeyAt: Date?,
        othersWrote: @escaping @MainActor () -> Bool, attempted: [MailboxStdinBuffer.Entry]
    ) async {
        // The session the line was typed into. A terminal that ended and was replaced meanwhile is another
        // session, and nothing here types into it.
        let session = terminalSurface.hcSession
        // The line is in the composer and its Return was not sent: the stranded hold, with its why. Looks in
        // this idle period read the composer (`withheldLine`).
        mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0.strandedPending = true }
        logMailboxDoorbellEntries(attempted, outcome: .doorbellSkipped, reason: "stranded", why: "return_cut")
        let outcome: MailboxDoorbellRecovery.Outcome
        if let refusal = MailboxDoorbellRecovery.refusal(harness: surfaceActivityTerminalKind(panelId: surfaceId),
            recoveries: mailboxStdinState.doorbell.ledger(for: surfaceId).withheldRecoveries) {
            outcome = .kept(refusal)
        } else {
            outcome = await MailboxDoorbellRecovery.run(MailboxDoorbellRecovery.Effects(
                look: { [weak self, weak terminalSurface] in
                    self?.mailboxDoorbellRecoveryLook(surfaceId: surfaceId, terminalSurface: terminalSurface,
                        operatorInputAt: operatorInputAt, operatorKeyAt: operatorKeyAt)
                        ?? MailboxDoorbellRecovery.Look(sameTarget: false, composer: .unread)
                },
                pressClear: { [weak terminalSurface, weak session] in
                    // The path `c11 send-key` takes.
                    guard let terminalSurface, let session, terminalSurface.hcSession === session,
                          let live = terminalSurface.surface else { return false }
                    let pressed = TerminalController.shared.sendNamedKey(live, keyName: MailboxDoorbellRecovery.clearKey,
                        stillLive: { [weak terminalSurface] in terminalSurface?.surface })
                    if pressed { terminalSurface.forceRefresh(reason: "mailbox.doorbellRecovery") }
                    return pressed
                },
                othersWrote: othersWrote))
        }
        MailboxDoorbellRecovery.logOutcome(panelID: surfaceId, outcome)
        // The looks above are long enough for the panel to close or move to another workspace. Its ledger went
        // with it; nothing is written here for a panel this workspace no longer holds.
        guard panels[surfaceId] != nil else { return }
        mailboxStdinState.doorbell.update(surfaceId: surfaceId) { MailboxDoorbellRecovery.record(outcome, in: &$0) }
        if outcome == .recovered, let first = attempted.first {
            // The mail is still unread. The look below writes why it waits now (the attempt used its idle
            // period), and the next idle edge, or the turn-less re-ring, rings it again.
            mailboxDispatcher?.logStdinRecheck(id: first.id, recipient: first.recipientName,
                reason: MailboxDoorbellRecovery.clearedRelook,
                nextMs: Int((MailboxDoorbellSequence.shortRecheck * 1000).rounded()), recipientPanel: surfaceId)
        }
        // Whatever the outcome, the hold is looked at afresh once this ring has ended: a line that stayed is
        // c11's own stranded line, and one someone typed over holds the mail as a draft does.
        scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: MailboxDoorbellSequence.shortRecheck)
    }

    /// C11-710: one read of the panel for `MailboxDoorbellRecovery`. The terminal is resolved now: a pause
    /// replaces the panel's native surface, so nothing captured before it is read.
    private func mailboxDoorbellRecoveryLook(
        surfaceId: UUID, terminalSurface: TerminalSurface?, operatorInputAt: Date?, operatorKeyAt: Date?
    ) -> MailboxDoorbellRecovery.Look {
        guard let terminalSurface, let panel = panels[surfaceId] as? TerminalPanel, panel.surface === terminalSurface,
              openCodeIdentityAllowsTypedMailbox(surfaceId: surfaceId) else {
            return MailboxDoorbellRecovery.Look(sameTarget: false, composer: .unread)
        }
        let untouched = terminalSurface.lastOperatorInputAt == operatorInputAt
            && terminalSurface.lastOperatorKeyAt == operatorKeyAt
            && !MailboxDoorbellSequence.textBoxHoldsUnsent(panel.textBoxContent)
        let harness = surfaceActivityTerminalKind(panelId: surfaceId)
        var composer = MailboxDoorbellRecovery.Composer.unread
        if let native = terminalSurface.surface,
           let region = TerminalController.shared.capturePromptInputRegion(surface: native, harness: harness) {
            let state = PromptInputClassifier.classify(region, harness: harness).state
            composer = MailboxDoorbellRecovery.composer(
                state: state, text: state == .draft ? PromptInputClassifier.composerText(region, harness: harness) : nil)
        }
        composer = MailboxDoorbellRecovery.composer(
            composer, askOpen: MailboxStdinDelivery.journalAskOpen(mailboxJournalSnapshot(surfaceId)))
        return MailboxDoorbellRecovery.Look(sameTarget: true,
            agentOwnsTerminal: mailboxAgentOwnsTerminal(surfaceId: surfaceId),
            operatorUntouched: untouched, composer: composer)
    }

    private func completeMailboxDoorbell(
        surfaceId: UUID,
        terminalSurface: TerminalSurface,
        nativeSurface: ghostty_surface_t,
        surfaceLifetimeID: UUID,
        operatorInputAt: Date?,
        attempted: [MailboxStdinBuffer.Entry],
        rearmOnFailure: Bool = true,
        submittedReason: String = "submitted",
        strandedLook: MailboxStrandedLineLook? = nil
    ) -> FeedAnswerSubmitOutcome {
        defer {
            mailboxStdinState.doorbell.endAttemptIfPresent(surfaceId: surfaceId)
            FeedAnswerInFlight.end(panelID: surfaceId)
        }
        if submittedReason == "submitted" {
            // C11-748: this ring's own line has just been pasted; what was counted against an older one ends.
            mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0.noteFreshLineWritten() }
        }
        var journalRefusal: String?
        let finish: (FeedAnswerSubmitOutcome, PromptInputState?, String?) -> FeedAnswerSubmitOutcome = { outcome, state, composer in
            // A journal turn that opened during the paste is the usual cause.
            // Name it so the log says why the line was left in the composer.
            let reason = outcome == .pastedNotSubmitted ? journalRefusal : nil
            let logged = reason ?? FeedAnswerFailureDisposition.make(for: outcome)?.code ?? "unavailable"
            if outcome == .pastedNotSubmitted || outcome == .submitUnconfirmed {
                // A new stranded series logs its first refusal again.
                if !self.mailboxStdinState.doorbell.ledger(for: surfaceId).strandedPending {
                    for entry in attempted {
                        self.mailboxDoorbellLastReason.removeValue(forKey: entry.id)
                    }
                }
                self.mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0.strandedPending = true }
            }
            if rearmOnFailure {
                self.logMailboxDoorbellEntries(attempted, outcome: .doorbellFailed, reason: logged)
            } else {
                self.logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: attempted, outcome: .doorbellFailed, reason: logged)
                return outcome
            }
            let rearm = MailboxDoorbellSequence.rearmAfterPasteFailure(
                outcome: outcome,
                state: state,
                composer: composer
            )
            self.scheduleMailboxDoorbellRearm(surfaceId: surfaceId, rearm: rearm)
            return outcome
        }
        guard let panel = panels[surfaceId] as? TerminalPanel,
              panel.surface === terminalSurface,
              panel.surface.nativeSurfaceLifetimeID == surfaceLifetimeID,
              let live = panel.surface.surface,
              live == nativeSurface else {
            return finish(.targetLost, nil, nil)
        }
        guard openCodeIdentityAllowsTypedMailbox(surfaceId: surfaceId) else {
            mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0.strandedPending = true }
            logMailboxDoorbellEntries(attempted, outcome: .doorbellFailed, reason: "opencode_identity_unbound")
            return .pastedNotSubmitted
        }
        // C11-748: for a line already in the composer, the key stamp the look read must stand too: a key or an
        // unsubmitted send since that look may not be drawn yet.
        let operatorInputUnchanged = panel.surface.lastOperatorInputAt == operatorInputAt
            && (strandedLook.map { panel.surface.lastOperatorKeyAt == $0.operatorKeyAt } ?? true)
        let harness = surfaceActivityTerminalKind(panelId: surfaceId)
        guard let region = TerminalController.shared.capturePromptInputRegion(surface: live, harness: harness) else {
            return finish(
                MailboxDoorbellSequence.preReturn(
                    rowIsCurrent: true,
                    operatorInputUnchanged: operatorInputUnchanged,
                    agentOwnsTerminal: true,
                    captured: false,
                    prompt: nil,
                    composer: nil
                ) ?? .pastedNotSubmitted,
                nil,
                nil
            )
        }
        let inputState = PromptInputClassifier.classify(region, harness: harness).state
        let composer = inputState == .draft ? PromptInputClassifier.composerText(region, harness: harness) : nil
        let journalSnapshot = mailboxJournalSnapshot(surfaceId)
        let journalTurnOpen = MailboxStdinDelivery.journalTurnOpen(journalSnapshot)
        let journalInterruptionSettling = MailboxStdinDelivery.journalInterruptionSettling(
            journalSnapshot,
            now: Date()
        )
        journalRefusal = MailboxStdinDelivery.journalAskOpen(journalSnapshot) ? MailboxDoorbell.dialogHold
            : journalTurnOpen ? "turn_open" : journalInterruptionSettling ? "interruption_settling" : nil
        // C11-712: the turn clock as it stands at this read. With the turn unknown, the Return goes in only
        // while this same read shows the agent idle; otherwise the line waits, held as a stranded line is.
        if !journalTurnOpen, !journalInterruptionSettling,
           mailboxPromptGate(surfaceId: surfaceId,
                             gate: mailboxDeliveryGate(surfaceId: surfaceId, terminalPanel: panel)) == .unknown {
            var idle = mailboxIdleScreenVerdict(region: region, harness: harness, native: live)
            if let seam = mailboxDoorbellIdleScreenForTesting { idle = seam(surfaceId) ?? .unread }
            if idle != .idle {
                journalRefusal = MailboxIdleScreen.hold
                return finish(.pastedNotSubmitted, inputState, composer)
            }
        }
        let owns = mailboxAgentOwnsTerminal(surfaceId: surfaceId)
        if let outcome = MailboxDoorbellSequence.preReturn(
            rowIsCurrent: true,
            operatorInputUnchanged: operatorInputUnchanged,
            agentOwnsTerminal: owns,
            captured: true,
            prompt: inputState,
            composer: composer,
            journalTurnOpen: journalTurnOpen,
            journalInterruptionSettling: journalInterruptionSettling
        ) {
            return finish(outcome, inputState, composer)
        }
        panel.surface.armFeedAnswerFlagLowerSuppression()
        let handedOff = panel.surface.sendKeyNow(.returnKey, captureNativeHandoff: true)
        panel.surface.clearFeedAnswerFlagLowerSuppression()
        let outcome = FeedAnswerHandoff.outcome(
            nativeHandoff: handedOff,
            startKind: .turnEnd
        ) { .unavailable }
        guard case .submitted = outcome else { return finish(outcome, inputState, composer) }
        recordMailboxDoorbellSubmitted(surfaceId: surfaceId, attempted: attempted, reason: submittedReason,
                                       via: .keyEvent, at: Date())
        return outcome
    }

    private func recordMailboxDoorbellSubmitted(surfaceId: UUID, attempted: [MailboxStdinBuffer.Entry], reason: String,
                                                via route: MailboxStdinDelivery.RingReturn, at returnAt: Date) {
        // The queue stays. The inbox stays. This submit covers every envelope
        // unread now, so a later idle edge does not ring them again. A new
        // envelope rings, and that ring covers the whole unread set.
        let queuedNow = mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId)
        let previouslyCovered = mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds
        let attemptedIds = Set(attempted.map(\.id))
        let newlyCovered = queuedNow.filter { !attemptedIds.contains($0.id) && !previouslyCovered.contains($0.id) }
        let unreadNow = MailboxDoorbellSequence.unreadIds(in: queuedNow)
        MailboxStdinDelivery.recordRingSubmitted(state: mailboxStdinState, surfaceId: surfaceId,
                                                 unread: unreadNow, via: route, at: returnAt)
        // Mail arriving during the paste was held as in_flight. This same
        // invitation covers it, so its trace must record the successful handoff.
        logMailboxDoorbellEntries(
            attempted + newlyCovered,
            outcome: .doorbell,
            reason: reason,
            bytes: MailboxDoorbell.text.utf8.count
        )
    }

    private func detachMailboxState(surfaceId: UUID) -> MailboxPanelTransfer {
        let buffer = mailboxStdinState.buffer.takePanel(surfaceId)
        let ledger = mailboxStdinState.doorbell.ledger(for: surfaceId)
        mailboxStdinState.doorbell.remove(surfaceId)
        let owner = mailboxDoorbellOwner(surfaceId: surfaceId)
        owner.workspace = nil
        mailboxDoorbellOwners.removeValue(forKey: surfaceId)
        var reasons: [String: String] = [:]
        for entry in buffer.queue {
            reasons[entry.id] = mailboxDoorbellLastReason.removeValue(forKey: entry.id)
        }
        // Do not end FeedAnswerInFlight: the same terminal and its existing
        // input transaction move together. Its callback follows `owner`.
        return MailboxPanelTransfer(
            buffer: buffer, ledger: ledger, owner: owner,
            recheckToken: mailboxDoorbellDeferTokens.removeValue(forKey: surfaceId),
            reasons: reasons,
            nativeFallback: mailboxNativeFallback.removeValue(forKey: surfaceId),
            nativeIdentity: mailboxNativeIdentity.removeValue(forKey: surfaceId),
            nativeProcess: mailboxNativeProcessIdentity.removeValue(forKey: surfaceId),
            nativeCovered: mailboxNativeCovered.removeValue(forKey: surfaceId),
            nativeInFlight: mailboxNativeInFlight.removeValue(forKey: surfaceId),
            nativeAttempt: mailboxNativeAttempts.removeValue(forKey: surfaceId)
        )
    }

    private func attachMailboxState(_ transfer: MailboxPanelTransfer, surfaceId: UUID) {
        mailboxStdinState.buffer.restorePanel(surfaceId, state: transfer.buffer)
        if transfer.ledger != .init() {
            mailboxStdinState.doorbell.update(surfaceId: surfaceId) { $0 = transfer.ledger }
        }
        mailboxDoorbellDeferTokens[surfaceId] = transfer.recheckToken
        mailboxDoorbellLastReason.merge(transfer.reasons) { _, moved in moved }
        mailboxNativeFallback[surfaceId] = transfer.nativeFallback
        mailboxNativeIdentity[surfaceId] = transfer.nativeIdentity
        mailboxNativeProcessIdentity[surfaceId] = transfer.nativeProcess
        mailboxNativeCovered[surfaceId] = transfer.nativeCovered
        mailboxNativeInFlight[surfaceId] = transfer.nativeInFlight
        mailboxNativeAttempts[surfaceId] = transfer.nativeAttempt
        if transfer.ledger != .init() || !transfer.buffer.queue.isEmpty
            || transfer.recheckToken != nil || transfer.nativeInFlight != nil {
            mailboxDoorbellOwners[surfaceId] = transfer.owner
        }
        transfer.owner.workspace = self
        if !transfer.buffer.queue.isEmpty, transfer.recheckToken == nil, !transfer.ledger.inFlight {
            scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: MailboxDoorbellSequence.shortRecheck)
        }
    }

    private func forgetMailboxDoorbell(surfaceId: UUID) {
        let queued = mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId)
        let covered = mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds
        logMailboxDoorbellEntriesOnce(surfaceId: surfaceId, entries: queued.filter { !covered.contains($0.id) },
                                     outcome: .doorbellSkipped, reason: "panel_closed")
        for entry in queued { mailboxDoorbellLastReason.removeValue(forKey: entry.id) }
        mailboxDoorbellOwners.removeValue(forKey: surfaceId)?.workspace = nil
        mailboxDoorbellDeferTokens.removeValue(forKey: surfaceId)
        if mailboxStdinState.doorbell.ledger(for: surfaceId).inFlight {
            FeedAnswerInFlight.end(panelID: surfaceId)
        }
        mailboxStdinState.doorbell.remove(surfaceId)
        mailboxNativeFallback.removeValue(forKey: surfaceId)
        mailboxNativeCovered.removeValue(forKey: surfaceId)
        mailboxNativeAttempts.removeValue(forKey: surfaceId)
        mailboxNativeIdentity.removeValue(forKey: surfaceId)
        mailboxNativeProcessIdentity.removeValue(forKey: surfaceId)
        mailboxNativeInFlight.removeValue(forKey: surfaceId)
    }

    private func forgetRetiredMailboxDoorbells(validSurfaceIds: Set<UUID>) {
        for surfaceId in mailboxStdinState.doorbell.surfaceIds.subtracting(validSurfaceIds) {
            forgetMailboxDoorbell(surfaceId: surfaceId)
        }
        mailboxDoorbellDeferTokens = mailboxDoorbellDeferTokens.filter { validSurfaceIds.contains($0.key) }
    }

    /// An agent's prompt edge rings. A shell prompt types nothing and drops
    /// the queue; the inbox still holds the envelopes.
    private func flushBufferedMailboxStdin(
        surfaceId: UUID,
        trigger: MailboxStdinBuffer.FlushTrigger
    ) {
        switch trigger {
        case .agentPrompt:
            ringMailboxDoorbellIfStillBuffered(surfaceId: surfaceId)
        case .shellPrompt:
            let dropped = mailboxStdinState.buffer.takeQueue(surfaceId: surfaceId)
            // A rescan for the next agent queues these again; its first look names its own hold, whatever was
            // logged before the shell prompt.
            for entry in dropped { mailboxDoorbellLastReason.removeValue(forKey: entry.id) }
            guard let dispatcher = mailboxDispatcher else { return }
            for entry in dropped {
                dispatcher.logStdinLifecycle(
                    id: entry.id,
                    recipient: entry.recipientName,
                    outcome: .doorbellSkipped,
                    reason: "shell_prompt",
                    recipientPanel: surfaceId
                )
            }
        }
    }

    /// Off-main inbox existence checks for the doorbell. Serial so a check
    /// observes a claim that a drain started before it.
    private static let mailboxPushIOQueue = DispatchQueue(
        label: "com.stage11.c11.mailbox.push-io",
        qos: .utility
    )


    /// Live gate inputs for one terminal panel. The delivery sequence reads
    /// this instead of reaching into the panel itself.
    private func mailboxDeliveryGate(
        surfaceId: UUID,
        terminalPanel: TerminalPanel,
        arrivingID: String? = nil
    ) -> MailboxStdinDelivery.Gate {
        let native = registeredNativeMailbox(surfaceId: surfaceId, arrivingID: arrivingID)
        let owns = mailboxAgentOwnsTerminal(surfaceId: surfaceId)
        return MailboxStdinDelivery.Gate(
            panelPresent: true,
            nativeRoute: native != nil,
            nativeCanQueue: native?.canQueue ?? false,
            isAgentKind: AreaSizePolicy.isAgentKind(surfaceActivityTerminalKind(panelId: surfaceId)),
            ownsTerminal: owns,
            ownershipPending: mailboxAgentOwnershipPending(surfaceId: surfaceId, owns: owns),
            lastOperatorKeyAt: terminalPanel.surface.lastOperatorKeyAt,
            inputTransactionActive: terminalPanel.surface.isInputTransactionActive,
            inputTransactionEpoch: terminalPanel.surface.inputTransactionEpoch,
            surfaceAttached: terminalPanel.surface.surface != nil,
            journalTurnOpen: MailboxStdinDelivery.journalTurnOpen(
                mailboxJournalSnapshot(surfaceId)
            ),
            journalAskOpen: MailboxStdinDelivery.journalAskOpen(mailboxJournalSnapshot(surfaceId)),
            remoteCoreWorking: remoteCoreWorking(surfaceId, owns: owns),
            remoteCoreWorkingSince: hcRemoteMailboxStatusSince[surfaceId],
            now: Date()
        )
    }

    /// C11H-237: the word this remote terminal's core last reported (after
    /// the C11H-123 stale filter) says its agent is working or blocked.
    private func remoteCoreWorking(_ surfaceId: UUID, owns: Bool) -> Bool {
        guard owns, hcRemoteStatusBindings[surfaceId] != nil || (panels[surfaceId] as? TerminalPanel)?.hcRemoteTarget != nil,
              let word = hcRemoteMailboxStatus[surfaceId] else { return false }
        return word == "working" || word == "blocked"
    }

    /// The turn clock's answer for this gate read.
    private func mailboxPromptGate(
        surfaceId: UUID,
        gate: MailboxStdinDelivery.Gate
    ) -> MailboxStdinBuffer.PromptGate {
        mailboxStdinState.buffer.promptGate(
            surfaceId: surfaceId,
            isAgentKind: gate.isAgentKind,
            agentOwnsTerminal: gate.ownsTerminal,
            journalTurnOpen: gate.journalTurnOpen,
            remoteCoreWorking: gate.remoteCoreWorking,
            now: gate.now
        )
    }

    /// A gate held only by an unsupported working edge looks again when that
    /// edge decays, so queued mail does not wait for a turn that never ends.
    private func scheduleMailboxDoorbellDecayRecheck(surfaceId: UUID, deadline: Date) {
        let delay = max(0.05, deadline.timeIntervalSinceNow)
        let covered = mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds
        if let entry = mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId).first(where: { !covered.contains($0.id) }) {
            mailboxDispatcher?.logStdinRecheck(id: entry.id, recipient: entry.recipientName,
                reason: "working_decay", nextMs: Int((delay * 1000).rounded()), recipientPanel: surfaceId,
                hold: "working_edge",
                holdSince: deadline.addingTimeInterval(-MailboxStdinBuffer.unsupportedWorkingDecay))
            onMailboxRecheckForTesting?(surfaceId, "working_decay")
        }
        scheduleMailboxDoorbellRecheck(surfaceId: surfaceId, after: delay)
    }

    /// The kernel's answer to "is this tab's interactive agent the process
    /// reading its terminal right now?" (`MailboxAgentForeground`).
    private func mailboxAgentOwnsTerminal(surfaceId: UUID) -> Bool {
        // C11H-87: a terminal on another machine has no local tty or PID; its
        // own core says who is in the foreground. Never local process state.
        if hcRemoteStatusBindings[surfaceId] != nil || (panels[surfaceId] as? TerminalPanel)?.hcRemoteTarget != nil {
            return hcRemoteAgentOwnsTerminal[surfaceId] ?? false
        }
        return MailboxAgentForeground.agentOwnsTerminal(
            process: mailboxStdinState.buffer.agentProcess(surfaceId: surfaceId),
            panelTTYName: panelTTYNames[surfaceId],
            kernel: mailboxKernel
        )
    }

    /// C11H-184: an agent hc reports but c11 has not confirmed: a local
    /// terminal whose live record shows one in front (recovery has not
    /// relearned it yet), or a remote terminal whose link is reconnecting.
    /// Bounded: past `ownershipPendingWindow` it reads as a panel c11 cannot
    /// ring again, so an agent the kernel never confirms does not wait forever.
    static let ownershipPendingWindow: TimeInterval = 120

    /// A read: the window is opened by hc's report (`notePendingOwnership`)
    /// or by a remote link starting to reconnect, never by this check.
    private func mailboxAgentOwnershipPending(surfaceId: UUID, owns: Bool, now: Date = Date()) -> Bool {
        guard !owns, let panel = panels[surfaceId] as? TerminalPanel else { return false }
        let remote = hcRemoteStatusBindings[surfaceId] != nil || panel.hcRemoteTarget != nil
        guard let since = remote ? hcRemoteMailboxReconnecting[surfaceId] : hcLocalOwnershipPendingSince[surfaceId] else {
            return false
        }
        return now.timeIntervalSince(since) < Self.ownershipPendingWindow
    }

    func hasLiveAttributedAgentWriter(surfaceId: UUID) -> Bool {
        guard panels[surfaceId] is TerminalPanel else { return false }
        return mailboxAgentOwnsTerminal(surfaceId: surfaceId)
    }

    /// The journal's live projection, as the mailbox gate takes it
    /// (`PanelLivenessDeriver.onJournalProjection`). A coalesced start may
    /// already have been superseded by its ask. Closing a prior prompt gate
    /// is safe; only a live boundary opens it.
    ///
    /// C11H-237: an error phase is a turn that ended (Claude's StopFailure),
    /// never a working one. When a journal turn that held the gate closes and
    /// nothing else rang, the doorbell looks once (`journal_turn_closed`).
    func noteJournalProjectionForMailbox(_ snapshot: JournalSnapshot?, boundary: JournalMailboxBoundary?, panelID: UUID) {
        let askOpen = MailboxStdinDelivery.journalAskOpen(snapshot)
        let askChanged = mailboxJournalAskOpen.contains(panelID) != askOpen
        if askOpen { mailboxJournalAskOpen.insert(panelID) } else { mailboxJournalAskOpen.remove(panelID) }
        var idleApplied = false
        if let boundary {
            idleApplied = noteMailboxBoundary(boundary, panelID: panelID)
        } else if let snapshot, [.working, .blocked].contains(snapshot.phase) {
            noteMailboxAgentLifecycle(surfaceId: panelID, source: .reported,
                activity: .working, at: Date(timeIntervalSince1970: Double(snapshot.observedAtMs) / 1000))
        }
        let looked = noteMailboxJournalTurn(snapshot, panelID: panelID, idleApplied: idleApplied, endedAt: boundary?.at)
        // C11-751: mail that was waiting when the agent's dialog opened or closed is looked at once, so its hold
        // says `dialog` exactly while one is open. A look the turn's own end already took is not repeated. The
        // look types nothing a ring check would not.
        if askChanged, !idleApplied, !looked, panels[panelID] != nil,
           mailboxStdinState.buffer.pendingCount(surfaceId: panelID) > 0 {
            onMailboxRecheckForTesting?(panelID, askOpen ? "journal_ask_opened" : "journal_ask_closed")
            ringMailboxDoorbellIfStillBuffered(surfaceId: panelID)
        }
    }

    /// C11H-237: one look when the journal's open turn closes while mail
    /// waits. A turn that stays open never looks again (each projection only
    /// records it). A remote agent's end counts as its idle edge when the
    /// machine's own core agrees it is no longer working
    /// (`remoteTurnEndConfirmed`); otherwise the ring decision's own rules
    /// (decay window, composer read) decide.
    /// True when it looked at the waiting mail (its own look, or the idle edge it applied).
    @discardableResult
    private func noteMailboxJournalTurn(_ snapshot: JournalSnapshot?, panelID: UUID, idleApplied: Bool,
                                        endedAt: Date? = nil) -> Bool {
        if MailboxStdinDelivery.journalTurnOpen(snapshot), let snapshot {
            mailboxJournalTurnOpenSince[panelID] = Date(timeIntervalSince1970: Double(snapshot.sinceMs) / 1000)
            mailboxJournalTurnEndedAt.removeValue(forKey: panelID)
            return false
        }
        guard let openSince = mailboxJournalTurnOpenSince.removeValue(forKey: panelID), !idleApplied,
              panels[panelID] != nil else { return false }
        let ended = endedAt ?? snapshot.map { Date(timeIntervalSince1970: Double($0.sinceMs) / 1000) } ?? Date()
        mailboxJournalTurnEndedAt[panelID] = ended
        if remoteTurnEndConfirmed(panelID) {
            noteMailboxAgentLifecycle(surfaceId: panelID, source: .reported, activity: .idle, at: ended)
            return true
        }
        let covered = mailboxStdinState.doorbell.ledger(for: panelID).coveredIds
        guard let entry = mailboxStdinState.buffer.queuedEntries(surfaceId: panelID)
            .first(where: { !covered.contains($0.id) }) else { return false }
        // The gate decides: on another machine it stays closed while that
        // machine's core says working (`MailboxStdinBuffer.promptGate`), so a
        // relayed end from a headless run nested in a running turn opens nothing.
        mailboxDispatcher?.logStdinRecheck(id: entry.id, recipient: entry.recipientName,
            reason: "journal_turn_closed", nextMs: 0, recipientPanel: entry.recipientPanelId ?? panelID,
            hold: "journal_turn", holdSince: openSince)
        onMailboxRecheckForTesting?(panelID, "journal_turn_closed")
        ringMailboxDoorbellIfStillBuffered(surfaceId: panelID)
        return true
    }

    /// C11H-237: an agent on another machine whose relayed hooks closed its
    /// journal turn, while that machine's core reports it idle, done or in an
    /// error, not working or blocked. Two independent sources agree the turn
    /// is over. A relayed hook alone is not enough: it carries no PID, so a
    /// headless run nested in the panel could have sent it.
    private func remoteTurnEndConfirmed(_ panelID: UUID) -> Bool {
        guard hcRemoteStatusBindings[panelID] != nil || (panels[panelID] as? TerminalPanel)?.hcRemoteTarget != nil,
              hcRemoteAgentOwnsTerminal[panelID] == true,
              let word = hcRemoteReportedStatus[panelID], ["idle", "done", "error"].contains(word),
              let snapshot = mailboxJournalSnapshot(panelID), !snapshot.isHistorical,
              [.idle, .error].contains(snapshot.phase) else { return false }
        return true
    }

    /// A journal turn edge for the mailbox gate (`JournalMailboxBoundary`).
    ///
    /// C11H-123: a terminal on another machine has no local process, so its
    /// edges never carry a PID. A turn edge the journal accepted for a Codex
    /// there (its turn end, relayed under the panel's hc owner) is that
    /// Codex's own report, not a headless run.
    /// True when the edge looked at the waiting mail: an idle edge's own flush, or the end of a turn with a
    /// prompt queued in it.
    @discardableResult
    func noteMailboxBoundary(_ boundary: JournalMailboxBoundary, panelID: UUID) -> Bool {
        if boundary.attached {
            noteMailboxAgentAttached(surfaceId: panelID, at: boundary.at, agentPid: boundary.pid)
            return false
        }
        let remotePanel = hcRemoteStatusBindings[panelID] != nil || (panels[panelID] as? TerminalPanel)?.hcRemoteTarget != nil
        let remoteCodex = remotePanel && mailboxJournalSnapshot(panelID)?.owner.agentKind == "codex"
        // C11H-237: a relayed turn start on another machine holds the mail
        // (holding is always safe); a relayed turn end alone opens nothing
        // there (`remoteTurnEndConfirmed` decides).
        let remoteStart = remotePanel && boundary.working
        let source: AgentLifecycleSource = boundary.headless && !remoteCodex && !remoteStart ? .headless : .reported
        // C11-751: the end of a turn that had a prompt queued in it is not an idle edge. Claude may already be
        // in that prompt's own turn, which sends no hook until its first tool call. The gate stays closed for
        // a settle time from the end, then the mail rings only on a screen that shows the agent idle
        // (`MailboxStdinBuffer.QueuedTurnEnd`). A turn the journal then learns of holds the mail in the usual
        // way, and its end rings it. The look here names the hold and arms its re-look.
        if source == .reported, !boundary.working, let queuedAt = boundary.queuedPromptAt, panels[panelID] != nil {
            if let pid = boundary.pid {
                mailboxStdinState.buffer.noteAgentProcess(surfaceId: panelID, process: .init(
                    pid: pid, startTime: MailboxAgentForeground.processTerminalInfo(pid: pid)?.startTime))
            }
            mailboxStdinState.buffer.noteTurnEndedWithQueuedPrompt(surfaceId: panelID, queuedAt: queuedAt,
                                                                   endedAt: boundary.at)
            ringMailboxDoorbellIfStillBuffered(surfaceId: panelID)
            return true
        }
        noteMailboxAgentLifecycle(
            surfaceId: panelID,
            source: source,
            activity: boundary.working ? .working : .idle,
            at: boundary.at,
            agentPid: boundary.pid
        )
        return source == .reported && !boundary.working
    }

    /// C11-407: classify the composer just before a socket Return. A failed
    /// renderer read is nil; a successful but unrecognized read is `.unknown`.
    /// Socket path; an operator's key reads only through
    /// `noteRemoteCodexReturnKey` (a remote Codex awaiting its next turn).
    func socketReturnInputRead(surfaceId: UUID) -> MailboxNoOpReturn.Read? {
        guard let read = readMailboxComposer(surfaceId) else { return nil }
        let region = read.region, state = read.state
        // C11H-123: a remote Codex whose next Return starts a turn is probed
        // too, so a Return that submitted nothing can take that turn back.
        let probes = mailboxDeliveryIncludesStdin(surfaceId: surfaceId) || remoteCodexAwaitingNextTurn(surfaceId) != nil
        let probe = probes && MailboxNoOpReturn.admits(state)
            ? MailboxNoOpReturn.Probe(
                region: region,
                mark: mailboxStdinState.buffer.noOpReturnMark(surfaceId: surfaceId, at: Date())
            )
            : nil
        return MailboxNoOpReturn.Read(
            state: state,
            probe: probe
        )
    }

    /// Only an empty or suggestion composer can be rechecked after Return to
    /// restore the mailbox idle period when that Return started no agent turn.
    func mailboxNoOpReturnProbe(surfaceId: UUID) -> MailboxNoOpReturn.Probe? {
        guard mailboxDeliveryIncludesStdin(surfaceId: surfaceId) || remoteCodexAwaitingNextTurn(surfaceId) != nil else { return nil }
        return socketReturnInputRead(surfaceId: surfaceId)?.probe
    }

    /// The composer as the doorbell reads it: the prompt region and its class.
    private func readMailboxComposer(_ surfaceId: UUID) -> (region: PromptRegionSnapshot, state: PromptInputState)? {
        if let seam = mailboxComposerReadForTesting { return seam(surfaceId) }
        let harness = surfaceActivityTerminalKind(panelId: surfaceId)
        guard let terminalPanel = panels[surfaceId] as? TerminalPanel,
              let native = terminalPanel.surface.surface,
              let region = TerminalController.shared.capturePromptInputRegion(surface: native, harness: harness) else {
            return nil
        }
        return (region, PromptInputClassifier.classify(region, harness: harness).state)
    }

    /// Look at the composer again `settle` after the Return. When it shows
    /// the Return started nothing, take the submit back and run the ring
    /// decision, so mail that waited behind that Return rings now.
    func checkMailboxNoOpReturn(surfaceId: UUID, probe: MailboxNoOpReturn.Probe) {
        if let seam = mailboxNoOpReturnCheckForTesting { seam(surfaceId, probe); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + MailboxNoOpReturn.settle) { [weak self] in
            MainActor.assumeIsolated {
                self?.finishMailboxNoOpReturn(surfaceId: surfaceId, probe: probe)
            }
        }
    }

    func finishMailboxNoOpReturn(surfaceId: UUID, probe: MailboxNoOpReturn.Probe) {
        guard let after = readMailboxComposer(surfaceId) else { return }
        let journal = mailboxJournalSnapshot(surfaceId)
        // C11H-123: a turn that only this Return started (a remote Codex's
        // next turn) is not evidence against the composer; anything stronger is.
        let returnStarted = CodexTurnAuthority.isReturnStartedTurn(journal)
        let retract = MailboxNoOpReturn.shouldRetract(
            probe: probe,
            after: after.region,
            afterState: after.state,
            journalTurnOpen: MailboxStdinDelivery.journalTurnOpen(journal) && !returnStarted
        )
        guard retract else { return }
        // The journal's idle boundary for it (`JournalMailboxBoundary`) opens
        // the gate, even when that turn's own working report keeps the
        // buffer from taking the submit back below.
        if returnStarted, let journal {
            appendRemoteCodexJournal(CodexTurnAuthority.retractReturnStart(owner: journal.owner, workspaceID: id, at: Date()))
        }
        guard mailboxStdinState.buffer.retractNoOpReturn(surfaceId: surfaceId, mark: probe.mark, now: Date()) else {
            return
        }
#if DEBUG
        dlog("mailbox.noop_return.retracted surface=\(surfaceId.uuidString.prefix(8))")
#endif
        ringMailboxDoorbellIfStillBuffered(surfaceId: surfaceId)
    }

    /// C11-568: the interactive agent registered behind each terminal panel,
    /// pinned by start time, for the quit-time process count.
    func relaunchAgentProcesses() -> [RelaunchProcessCount.Agent] {
        panels.keys.compactMap { surfaceId in
            guard panels[surfaceId] is TerminalPanel,
                  let process = mailboxStdinState.buffer.agentProcess(surfaceId: surfaceId) else { return nil }
            return RelaunchProcessCount.Agent(panelId: surfaceId, pid: process.pid, startTime: process.startTime)
        }
    }

    /// A session started or re-attached in this panel (C11-398). The turn is
    /// unknown until the harness reports an edge, and the ring decision runs
    /// for mail already queued. Without the interactive PID the start came
    /// from a headless run, which never unseats the panel's agent.
    func noteMailboxAgentAttached(surfaceId: UUID, at eventAt: Date, agentPid: pid_t?) {
        guard panels[surfaceId] != nil, let agentPid else { return }
        mailboxStdinState.buffer.noteAgentProcess(
            surfaceId: surfaceId,
            process: .init(
                pid: agentPid,
                startTime: MailboxAgentForeground.processTerminalInfo(pid: agentPid)?.startTime
            )
        )
        mailboxStdinState.buffer.noteAgentAttached(surfaceId: surfaceId, at: eventAt)
        retryCarriedMailboxClaim(surfaceId: surfaceId)
        flushBufferedMailboxStdin(surfaceId: surfaceId, trigger: .agentPrompt)
        rescanMailboxInboxForLateAgent(surfaceId: surfaceId)
    }

    /// C11H-445: queue the unread mail this panel's inbox holds and its queue
    /// does not, once push is on for it. Mail that arrived while the panel
    /// read as a shell (a launch still at its startup shell, an agent started
    /// in a shell that had mail) was copied but never queued, and only the
    /// queue rings. Only mail this app process accepted; the inbox read runs
    /// off main, and every ring check still applies to what it queues.
    private func rescanMailboxInboxForLateAgent(surfaceId: UUID) {
        guard panels[surfaceId] is TerminalPanel, mailboxDeliveryIncludesStdin(surfaceId: surfaceId),
              let stateURL = mailboxDispatcher?.stateURL ?? mailboxStateURLForTesting else { return }
        let skipping = Set(mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId).map(\.id))
            .union(mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds)
        let title = PanelMetadataStore.shared.metadataValue(workspaceId: id, surfaceId: surfaceId,
                                                            key: MetadataKey.title) as? String
        let name = title.flatMap { $0.isEmpty ? nil : $0 } ?? "id:\(surfaceId.uuidString)"
        let origin = id
        let inbox = MailboxLayout.inboxURL(state: stateURL, workspaceId: origin, panelId: surfaceId)
        let owner = mailboxDoorbellOwner(surfaceId: surfaceId)
        Self.mailboxPushIOQueue.async {
            let found = MailboxStdinDelivery.inboxEntriesToQueue(
                inbox: inbox, inboxWorkspaceId: origin, panelId: surfaceId, recipientName: name,
                skipping: skipping, since: MailboxStdinDelivery.processStartedAt)
            guard !found.isEmpty else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let workspace = owner.workspace,
                          workspace.mailboxDeliveryIncludesStdin(surfaceId: surfaceId) else { return }
                    let queued = Set(workspace.mailboxStdinState.buffer.queuedEntries(surfaceId: surfaceId).map(\.id))
                    let covered = workspace.mailboxStdinState.doorbell.ledger(for: surfaceId).coveredIds
                    var added = 0
                    for entry in found where !queued.contains(entry.id) && !covered.contains(entry.id) {
                        if let evicted = workspace.mailboxStdinState.buffer.enqueue(surfaceId: surfaceId, entry: entry) {
                            workspace.mailboxDispatcher?.logStdinLifecycle(id: evicted.id, recipient: evicted.recipientName,
                                outcome: .evicted, recipientPanel: evicted.recipientPanelId)
                        }
                        workspace.mailboxDispatcher?.logStdinLifecycle(id: entry.id, recipient: entry.recipientName,
                            outcome: .buffered, reason: "inbox_rescan", recipientPanel: surfaceId)
                        added += 1
                    }
                    guard added > 0 else { return }
                    workspace.onMailboxInboxRescanForTesting?(surfaceId, added)
                    workspace.ringMailboxDoorbellIfStillBuffered(surfaceId: surfaceId)
                }
            }
        }
    }

    /// A surviving hc terminal does not repeat the agent's SessionStart.
    /// Detection restores only process ownership here, preserving turn and
    /// attention state and leaving the existing composer/receipt guard intact.
    func relearnMailboxAgentProcess(surfaceId: UUID, process: MailboxStdinBuffer.AgentProcess) {
        guard panels[surfaceId] is TerminalPanel,
              MailboxAgentForeground.processTerminalInfo(pid: process.pid)?.startTime == process.startTime,
              mailboxStdinState.buffer.relearnAgentProcess(surfaceId: surfaceId, process: process) else { return }
        hcLocalOwnershipPendingSince.removeValue(forKey: surfaceId)
        retryCarriedMailboxClaim(surfaceId: surfaceId)
        flushBufferedMailboxStdin(surfaceId: surfaceId, trigger: .agentPrompt)
    }

    /// Diagnostic read of the process learned from an interactive hook or
    /// authoritative local recovery; reject a PID reused since that observation.
    func mailboxAgentPID(surfaceId: UUID) -> pid_t? {
        guard let process = mailboxStdinState.buffer.agentProcess(surfaceId: surfaceId),
              let birth = process.startTime,
              MailboxAgentForeground.processTerminalInfo(pid: process.pid)?.startTime == birth else { return nil }
        return process.pid
    }

    /// An agent lifecycle edge for the mailbox gate. `reported` edges come
    /// from explicit turn-end and turn-start reports (`report_agent_activity`
    /// without `--source=notification`, the Codex turn-complete notify);
    /// `submit` is a Return typed into the tab. Notification-inferred
    /// idleness is deliberately not an input here. `at` is the edge's own
    /// event time, captured before any thread hop.
    func noteMailboxAgentLifecycle(
        surfaceId: UUID,
        source: AgentLifecycleSource,
        activity: SidebarActivityState,
        at eventAt: Date = Date(),
        agentPid: pid_t? = nil
    ) {
        guard panels[surfaceId] != nil else { return }
        switch source {
        case .reported:
            // Pin the process by its start time, read now while it reports.
            let startTime = agentPid.flatMap {
                MailboxAgentForeground.processTerminalInfo(pid: $0)?.startTime
            }
            MailboxStdinDelivery.noteReported(
                state: mailboxStdinState,
                surfaceId: surfaceId,
                activity: activity,
                at: eventAt,
                agentPid: agentPid,
                processStartTime: startTime,
                flush: {
                self.flushBufferedMailboxStdin(surfaceId: surfaceId, trigger: .agentPrompt)
            }
            )
        case .submit:
            mailboxStdinState.buffer.noteSubmit(surfaceId: surfaceId, at: eventAt)
            noteRemoteCodexTurnStart(surfaceId: surfaceId, at: eventAt)
        case .headless:
            // A headless run nested in the tab (`claude -p` from the agent's
            // own shell tool) must not unseat the interactive agent that still
            // owns the terminal; it only marks a tab with no such agent.
            guard !mailboxAgentOwnsTerminal(surfaceId: surfaceId) else { return }
            mailboxStdinState.buffer.noteAgentProcess(surfaceId: surfaceId, process: nil)
            mailboxStdinState.buffer.noteAgentTurn(surfaceId: surfaceId, atPrompt: false, at: eventAt)
        case .inferred:
            return
        }
    }

    func refreshSplitButtonTooltips() {
        let tooltips = Self.currentSplitButtonTooltips()
        var configuration = bonsplitController.configuration
        guard configuration.appearance.splitButtonTooltips != tooltips else { return }
        configuration.appearance.splitButtonTooltips = tooltips
        bonsplitController.configuration = configuration
    }

    // MARK: - Surface ID to Panel ID Mapping

    /// Mapping from bonsplit TabID (surface ID) to panel UUID
    private var bonsplitTabIdToTabId: [TabID: UUID] = [:]

    /// Tab IDs that are allowed to close even if they would normally require confirmation.
    /// This is used by app-level confirmation prompts (e.g., Cmd+W "Close Tab?") so the
    /// Bonsplit delegate doesn't block the close after the user already confirmed.
    private var forceCloseBonsplitTabIds: Set<TabID> = []

    /// Tab IDs that are currently showing (or about to show) a close confirmation prompt.
    /// Prevents repeated close gestures (e.g., middle-click spam) from stacking dialogs.
    private var pendingCloseConfirmBonsplitTabIds: Set<TabID> = []

    /// Tab IDs whose next close attempt should be treated as an explicit
    /// workspace-close gesture from the user (the tab-strip X button, or Cmd+W when
    /// the shortcut preference is set to close the workspace on the last surface),
    /// rather than an internal close/move flow.
    private var explicitUserCloseBonsplitTabIds: Set<TabID> = []

    /// Deterministic tab selection to apply after a tab closes.
    /// Keyed by the closing tab ID, value is the tab ID we want to select next.
    private var postCloseSelectBonsplitTabId: [TabID: TabID] = [:]
    /// Panel IDs that were in a pane when a pane-close operation was approved.
    /// Bonsplit pane-close does not emit per-tab didClose callbacks.
    private var pendingAreaClosePanelIds: [UUID: [UUID]] = [:]
    /// C11-527: last known window-point frame of each area, so `area.closed` can name
    /// where the removed divider stood. Updated from Bonsplit geometry callbacks.
    private var lastAreaFramesForJournal: [UUID: [String: Double]] = [:]
    /// C11-527: areas seen in this workspace's Bonsplit tree. Bonsplit removes an
    /// emptied area internally (last tab closed, or a tab moved out) without
    /// calling `didClosePane`, so closes are found by diffing against this set.
    private var knownAreaIdsForJournal: Set<UUID> = []
    private var pendingClosedBrowserRestoreSnapshots: [TabID: ClosedBrowserPanelRestoreSnapshot] = [:]
    private var isApplyingPanelSelection = false
    private struct PendingPanelSelectionRequest {
        let bonsplitTabId: TabID
        let pane: PaneID
        let reassertAppKitFocus: Bool
        let focusIntent: PanelFocusIntent?
        let previousTerminalHostedView: GhosttySurfaceScrollView?
    }
    private var pendingPanelSelection: PendingPanelSelectionRequest?
    private var isReconcilingFocusState = false
    private var focusReconcileScheduled = false
#if DEBUG
    private(set) var debugFocusReconcileScheduledDuringDetachCount: Int = 0
    private var debugLastDidMovePanelTimestamp: TimeInterval = 0
    private var debugDidMovePanelEventCount: UInt64 = 0
#endif
    private var layoutFollowUpObservers: [NSObjectProtocol] = []
    private var layoutFollowUpPanelsCancellable: AnyCancellable?
    private var surfaceShapeBreadcrumbCancellable: AnyCancellable?
    private var layoutFollowUpTimeoutWorkItem: DispatchWorkItem?
    private var layoutFollowUpReason: String?
    private var layoutFollowUpTerminalFocusPanelId: UUID?
    private var layoutFollowUpBrowserPanelId: UUID?
    private var layoutFollowUpBrowserExitFocusPanelId: UUID?
    private var layoutFollowUpNeedsGeometryPass = false
    private var layoutFollowUpAttemptScheduled = false
    private var layoutFollowUpAttemptVersion: Int = 0
    private var layoutFollowUpStalledAttemptCount = 0
    static let defaultLayoutFollowUpTimeout: TimeInterval = 2
#if DEBUG
    private var debugLayoutFlushCount: UInt64 = 0
#endif
    private var isAttemptingLayoutFollowUp = false
    private var isNormalizingPinnedPanelOrder = false
    private var pendingNonFocusSplitFocusReassert: PendingNonFocusSplitFocusReassert?
    private var nonFocusSplitFocusReassertGeneration: UInt64 = 0

    private struct PendingNonFocusSplitFocusReassert {
        let generation: UInt64
        let preferredPanelId: UUID
        let splitPanelId: UUID
    }

    struct DetachedPanelTransfer {
        let panelId: UUID
        let panel: any Panel
        let title: String
        let icon: String?
        let iconImageData: Data?
        let kind: String?
        let isLoading: Bool
        let isPinned: Bool
        let directory: String?
        let cachedTitle: String?
        let customTitle: String?
        let customColor: String?
        /// Tab `icon` metadata, for the badge of the re-created tab.
        let panelIcon: String?
        /// C11-490: the panel's whole metadata entry with its sources, flag
        /// and delegation included, restored as-is under the new workspace.
        let metadata: PanelMetadataStore.SurfaceEntry
        let manuallyUnread: Bool
        let derivedActivity: SidebarActivityState?
        let isAgentCold: Bool
        let detectedTerminalType: String?
        let activityState: BonsplitTabActivityState?
        /// When the surface entered its sheet-visible state, so a moved tab keeps its clock.
        let panelSheetStatusEntered: PanelSheetStatusEntry?
        /// The last command start/finish, so a moved terminal keeps its `active` clock.
        let shellEdgeAt: Date?
        /// The shell reports its tty once, so a moved terminal keeps it for
        /// the tree, port scanning, agent detection and the mailbox doorbell.
        let ttyName: String?
        /// Queue, process identity, ring limits and async callback receiver.
        let mailbox: MailboxPanelTransfer
    }

    private var detachingBonsplitTabIds: Set<TabID> = []
    private var pendingDetachedSurfaces: [TabID: DetachedPanelTransfer] = [:]
    private var activeDetachCloseTransactions: Int = 0
    private var isDetachingCloseTransaction: Bool { activeDetachCloseTransactions > 0 }
    /// C11H-24: >0 while a close that is not an explicit end runs (shell
    /// exit); those closes detach and never end an hc session. Session
    /// restore is covered by `isApplyingSessionSnapshot` (3A).
    var hcExplicitEndSuppressionDepth = 0

#if DEBUG
    private func debugElapsedMs(since start: TimeInterval) -> String {
        let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
        return String(format: "%.2f", ms)
    }
#endif

    func tabIdFromBonsplitTabId(_ bonsplitTabId: TabID) -> UUID? {
        bonsplitTabIdToTabId[bonsplitTabId]
    }

    func markExplicitClose(bonsplitTabId: TabID) {
        explicitUserCloseBonsplitTabIds.insert(bonsplitTabId)
    }

    /// C11H-309 test seam: stands in for the key window's first-responder
    /// terminal in `closePanel`'s drifted-mapping fallback.
    var firstResponderPanelIdForTesting: UUID?

    /// C11H-309 test seam: the Bonsplit mapping drift `closePanel` guards
    /// against (a split-tree mutation in flight).
    func forgetBonsplitMappingForTesting(panelId: UUID) {
        bonsplitTabIdToTabId = bonsplitTabIdToTabId.filter { $0.value != panelId }
    }

    func bonsplitTabIdFromTabId(_ panelId: UUID) -> TabID? {
        bonsplitTabIdToTabId.first { $0.value == panelId }?.key
    }

    /// Resolve the bonsplit pane hosting the given panel.
    ///
    /// Walks `bonsplitController.allPaneIds` searching for a pane whose tabs
    /// include the panel's surface id. Used by split primitives to find the
    /// source pane of a split and by `WorkspaceLayoutExecutor` to resolve the
    /// pane that hosts a just-created panel for pane-metadata writes.
    ///
    /// O(panes * tabsPerPane) worst case; workspaces in the field have
    /// single-digit pane counts so the cost is negligible.
    func paneIdForPanel(_ panelId: UUID) -> PaneID? {
        guard let bonsplitTabId = bonsplitTabIdFromTabId(panelId) else { return nil }
        for paneId in bonsplitController.allPaneIds {
            if bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == bonsplitTabId }) {
                return paneId
            }
        }
        return nil
    }

    /// C11-228: drive each panel's lifecycle (active ↔ throttled) from the
    /// model on selection edges. `TerminalPanelView` also drives it, but a
    /// deselected workspace's subtree sits in a hidden hosting controller whose
    /// body often never re-evaluates, so its `false` edge was lost. Uses the
    /// view's visibility rule; `applyVisibility` is idempotent and keeps
    /// operator-pinned `hibernated`, so firing from both paths is safe.
    func applyPanelVisibility(workspaceVisible: Bool) {
        let focusedId = focusedPanelId
        for paneId in bonsplitController.allPaneIds {
            let selectedBonsplitTabId = bonsplitController.selectedTab(inPane: paneId)?.id
            for bonsplitTab in bonsplitController.tabs(inPane: paneId) {
                guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id) else { continue }
                let isVisible = WorkspaceContentView.panelVisibleInUI(
                    isWorkspaceVisible: workspaceVisible,
                    isSelectedInPane: bonsplitTab.id == selectedBonsplitTabId,
                    isFocused: panelId == focusedId
                )
                switch panels[panelId] {
                case let terminal as TerminalPanel:
                    terminal.applyVisibility(isVisible)
                case let browser as BrowserPanel:
                    browser.applyVisibility(isVisible)
                default:
                    break
                }
            }
        }
    }

    private func installBrowserPanelSubscription(_ browserPanel: BrowserPanel) {
        let subscription = Publishers.CombineLatest3(
            browserPanel.$pageTitle.removeDuplicates(),
            browserPanel.$isLoading.removeDuplicates(),
            browserPanel.$faviconPNGData.removeDuplicates(by: { $0 == $1 })
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self, weak browserPanel] _, isLoading, favicon in
            guard let self = self,
                  let browserPanel = browserPanel,
                  let bonsplitTabId = self.bonsplitTabIdFromTabId(browserPanel.id) else { return }
            guard let existing = self.bonsplitController.tab(bonsplitTabId) else { return }

            let nextTitle = browserPanel.displayTitle
            if self.panelTitles[browserPanel.id] != nextTitle {
                self.panelTitles[browserPanel.id] = nextTitle
            }
            let resolvedTitle = self.resolvedPanelTitle(panelId: browserPanel.id, fallback: nextTitle)
            let sidebarLabel = TitleFormatting.sidebarLabel(from: resolvedTitle)
            let titleUpdate: String? = existing.title == sidebarLabel ? nil : sidebarLabel
            let faviconUpdate: Data?? = existing.iconImageData == favicon ? nil : .some(favicon)
            let loadingUpdate: Bool? = existing.isLoading == isLoading ? nil : isLoading

            guard titleUpdate != nil || faviconUpdate != nil || loadingUpdate != nil else { return }
            self.bonsplitController.updateTab(
                bonsplitTabId,
                title: titleUpdate,
                iconImageData: faviconUpdate,
                hasCustomTitle: self.panelCustomTitles[browserPanel.id] != nil,
                isLoading: loadingUpdate,
                detail: titleUpdate == nil
                    ? nil
                    : self.panelDetailReplacingTitle(bonsplitTabId: bonsplitTabId, with: resolvedTitle)
            )
        }
        panelSubscriptions[browserPanel.id] = subscription
        if browserPanel.sticksAsPreferred {
            setPreferredBrowserProfileID(browserPanel.profileID)
        }
    }

    func setPreferredBrowserProfileID(_ profileID: UUID?) {
        guard let profileID else {
            preferredBrowserProfileID = nil
            return
        }
        guard BrowserProfileStore.shared.profileDefinition(id: profileID) != nil else { return }
        preferredBrowserProfileID = profileID
    }

    private func resolvedNewBrowserProfileID(
        preferredProfileID: UUID? = nil,
        sourcePanelId: UUID? = nil
    ) -> UUID {
        func available(_ profileID: UUID?) -> UUID? {
            guard let profileID,
                  BrowserProfileStore.shared.profileDefinition(id: profileID) != nil,
                  !BrowserProfileStore.shared.isReserved(profileID) else { return nil }
            return profileID
        }

        if let profileID = available(preferredProfileID) {
            return profileID
        }
        if let sourcePanelId,
           let sourceBrowserPanel = browserPanel(for: sourcePanelId),
           sourceBrowserPanel.sticksAsPreferred,
           let profileID = available(sourceBrowserPanel.profileID) {
            return profileID
        }
        if let profileID = available(preferredBrowserProfileID) {
            return profileID
        }
        return available(BrowserProfileStore.shared.effectiveLastUsedProfileID)
            ?? BrowserProfileStore.shared.builtInDefaultProfileID
    }

    private func declareMarkdownTitleFromPanel(_ markdownPanel: MarkdownPanel) {
        guard let path = markdownPanel.filePath, !path.isEmpty else { return }
        let title = markdownPanel.displayTitle
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        _ = try? PanelMetadataStore.shared.setMetadata(
            workspaceId: id,
            surfaceId: markdownPanel.id,
            partial: ["title": title],
            mode: .merge,
            source: .declare
        )
        syncPanelTitleFromMetadata(panelId: markdownPanel.id)
    }

    private func installMarkdownPanelSubscription(_ markdownPanel: MarkdownPanel) {
        // Declare the filename as the surface manifest title synchronously so
        // `cmux get-metadata --key title` reflects it right after open,
        // without waiting on Combine's main-queue delivery.
        declareMarkdownTitleFromPanel(markdownPanel)

        let subscription = markdownPanel.$displayTitle
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak markdownPanel] newTitle in
                guard let self,
                      let markdownPanel else { return }

                // Keep the declared title in sync when the panel's filename
                // changes (e.g. via the empty-state bind flow). Source
                // `.declare` yields to an explicit `cmux set-title`.
                if markdownPanel.filePath != nil,
                   !newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    _ = try? PanelMetadataStore.shared.setMetadata(
                        workspaceId: self.id,
                        surfaceId: markdownPanel.id,
                        partial: ["title": newTitle],
                        mode: .merge,
                        source: .declare
                    )
                    self.syncPanelTitleFromMetadata(panelId: markdownPanel.id)
                    return
                }

                guard let bonsplitTabId = self.bonsplitTabIdFromTabId(markdownPanel.id),
                      let existing = self.bonsplitController.tab(bonsplitTabId) else { return }

                if self.panelTitles[markdownPanel.id] != newTitle {
                    self.panelTitles[markdownPanel.id] = newTitle
                }
                let resolvedTitle = self.resolvedPanelTitle(panelId: markdownPanel.id, fallback: newTitle)
                let sidebarLabel = TitleFormatting.sidebarLabel(from: resolvedTitle)
                guard existing.title != sidebarLabel else { return }
                self.bonsplitController.updateTab(
                    bonsplitTabId,
                    title: sidebarLabel,
                    hasCustomTitle: self.panelCustomTitles[markdownPanel.id] != nil,
                    detail: self.panelDetailReplacingTitle(bonsplitTabId: bonsplitTabId, with: resolvedTitle)
                )
            }
        panelSubscriptions[markdownPanel.id] = subscription
    }

    private func browserRemoteWorkspaceStatusSnapshot() -> BrowserRemoteWorkspaceStatus? {
        guard let target = remoteDisplayTarget else { return nil }
        return BrowserRemoteWorkspaceStatus(
            target: target,
            connectionState: remoteConnectionState,
            heartbeatCount: remoteHeartbeatCount,
            lastHeartbeatAt: remoteLastHeartbeatAt
        )
    }

    private func applyBrowserRemoteWorkspaceStatusToPanels() {
        let snapshot = browserRemoteWorkspaceStatusSnapshot()
        for panel in panels.values {
            guard let browserPanel = panel as? BrowserPanel else { continue }
            browserPanel.setRemoteWorkspaceStatus(snapshot)
        }
    }

    // MARK: - Panel Access

    func panel(for bonsplitTabId: TabID) -> (any Panel)? {
        guard let panelId = tabIdFromBonsplitTabId(bonsplitTabId) else { return nil }
        return panels[panelId]
    }

    func terminalPanel(for panelId: UUID) -> TerminalPanel? {
        panels[panelId] as? TerminalPanel
    }

    func browserPanel(for panelId: UUID) -> BrowserPanel? {
        panels[panelId] as? BrowserPanel
    }

    /// C11-25 commit 8: rehydrate workspace + panel lifecycle state from
    /// `lifecycle_state` canonical metadata after a `c11 restore` /
    /// blueprint apply. Called by `WorkspaceLayoutExecutor` once all
    /// surfaces and metadata are materialized.
    ///
    /// For browser panels with `lifecycle_state == "hibernated"`:
    ///   `setHibernated(true)` re-triggers the snapshot+terminate path
    ///   so the restored panel ends up in the same operator-pinned
    ///   state. Snapshots are in-memory only in C11-25, so the
    ///   placeholder will render a neutral background until the
    ///   operator resumes — operator accepted in §0a.
    ///
    /// For terminals/markdown the canonical metadata is preserved but
    /// no runtime change is dispatched (auto-throttle handles
    /// visibility; explicit terminal hibernate is deferred).
    ///
    /// `isHibernated` is rebuilt from "any browser panel hibernated".
    func restoreLifecycleStateFromMetadata() {
        var anyHibernated = false
        for (panelId, panel) in panels {
            let snapshot = PanelMetadataStore.shared.getMetadata(
                workspaceId: id,
                surfaceId: panelId
            )
            guard let stateStr = snapshot.metadata[MetadataKey.lifecycleState] as? String,
                  let state = PanelLifecycleState(rawValue: stateStr) else {
                continue
            }
            if state == .hibernated {
                anyHibernated = true
                if let browser = panel as? BrowserPanel {
                    browser.setHibernated(true)
                }
            }
        }
        if isHibernated != anyHibernated {
            isHibernated = anyHibernated
        }
    }

    /// C11-25: hibernate every browser panel in the workspace and flip
    /// the workspace-level flag. Terminals stay on the auto-throttle
    /// path (workspace deselect already pauses libghostty rendering;
    /// SIGSTOP for terminals is deferred). Markdown surfaces are
    /// unaffected. Idempotent.
    func hibernate() {
        for panel in panels.values {
            if let browser = panel as? BrowserPanel {
                browser.setHibernated(true)
            }
        }
        isHibernated = true
    }

    /// C11-25: resume the workspace. Browser panels transition out of
    /// `.hibernated` (back to `.active`); the auto-throttle path takes
    /// it from there based on visibility. Idempotent.
    func resume() {
        for panel in panels.values {
            if let browser = panel as? BrowserPanel {
                browser.setHibernated(false)
            }
        }
        isHibernated = false
    }

    func markdownPanel(for panelId: UUID) -> MarkdownPanel? {
        panels[panelId] as? MarkdownPanel
    }

    private func panelKindName(for panel: any Panel) -> String {
        switch panel.panelType {
        case .terminal:
            return PanelKind.terminal
        case .browser:
            return PanelKind.browser
        case .markdown:
            return PanelKind.markdown
        }
    }

    func resolvedPanelTitle(panelId: UUID, fallback: String) -> String {
        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackTitle = trimmedFallback.isEmpty ? String(localized: "panel.displayName.fallback", defaultValue: "Panel") : trimmedFallback
        if let custom = panelCustomTitles[panelId]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        return fallbackTitle
    }

    private func syncPinnedStateForPanel(_ bonsplitTabId: TabID, panelId: UUID) {
        let isPinned = pinnedPanelIds.contains(panelId)
        if let panel = panels[panelId] {
            bonsplitController.updateTab(
                bonsplitTabId,
                kind: .some(panelKindName(for: panel)),
                isPinned: isPinned
            )
        } else {
            bonsplitController.updateTab(bonsplitTabId, isPinned: isPinned)
        }
    }

    private func hasUnreadNotification(panelId: UUID) -> Bool {
        AppDelegate.shared?.notificationStore?.hasUnreadNotification(forWorkspaceId: id, surfaceId: panelId) ?? false
    }

    func attentionSnapshot(panelId: UUID) -> PanelAttentionSnapshot {
        attentionByPanel[panelId]
            ?? PanelAttentionSnapshot(
                workspaceId: id,
                surfaceId: panelId,
                flagReason: nil,
                flagRaisedAt: nil,
                suppressed: false
            )
    }

    func setAttentionSnapshot(_ snapshot: PanelAttentionSnapshot?, forSurface surfaceId: UUID) {
        GraphChurnMeter.note(.attentionWrite)
        // C11H-238: removing an absent key still republishes a `@Published`
        // dictionary, so remove only what is there.
        if snapshot?.delegated != true, delegationOwnerTitlesByPanel[surfaceId] != nil {
            delegationOwnerTitlesByPanel.removeValue(forKey: surfaceId)
        }
        if let snapshot, snapshot.isFlagged || snapshot.suppressed {
            if attentionByPanel[surfaceId] != snapshot {
                attentionByPanel[surfaceId] = snapshot
            }
        } else if attentionByPanel[surfaceId] != nil {
            attentionByPanel.removeValue(forKey: surfaceId)
        }
        storeDelegationDepth(forSurface: surfaceId)
        syncSurfacePanelActivityStateForPanel(surfaceId)
        (panels[surfaceId] as? TerminalPanel)?.surface.hostedView.updateFlagBanner()
    }

    /// Re-read a delegate's depth after a delegation change above it.
    func refreshDelegationDepth(forSurface surfaceId: UUID) {
        guard storeDelegationDepth(forSurface: surfaceId) else { return }
        syncSurfacePanelActivityStateForPanel(surfaceId)
    }

    /// Delegate hops ending at this panel: 0 when it is not a delegate.
    func delegationDepth(panelId: UUID) -> Int {
        delegationDepthByPanel[panelId] ?? 0
    }

    @discardableResult
    private func storeDelegationDepth(forSurface surfaceId: UUID) -> Bool {
        let depth = attentionByPanel[surfaceId]?.delegated == true
            ? max(1, PanelAttentionIndex.shared.delegationDepth(of: surfaceId))
            : 0
        guard (delegationDepthByPanel[surfaceId] ?? 0) != depth else { return false }
        if depth > 0 {
            delegationDepthByPanel[surfaceId] = depth
        } else {
            delegationDepthByPanel.removeValue(forKey: surfaceId)
        }
        return true
    }

    func setDelegationOwnerTitle(_ title: String?, forSurface surfaceId: UUID) {
        let normalized = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = normalized?.isEmpty == false ? normalized : nil
        guard delegationOwnerTitlesByPanel[surfaceId] != resolved else { return }
        if let resolved {
            delegationOwnerTitlesByPanel[surfaceId] = resolved
        } else {
            delegationOwnerTitlesByPanel.removeValue(forKey: surfaceId)
        }
        syncSurfacePanelActivityStateForPanel(surfaceId)
    }

    /// `terminalKind` lets a caller that has already read the surface's kind
    /// hand it in. The sidebar roster reads it for its agent test and would
    /// otherwise pay for the same lookup twice per surface, per evaluation.
    func resolvedSurfacePanelActivityState(
        panelId: UUID,
        hasExactSurfaceNotification: Bool? = nil,
        terminalKind: String?? = nil
    ) -> BonsplitTabActivityState? {
        let attention = attentionSnapshot(panelId: panelId)
        return PanelActivityResolver.resolve(
            hasExactSurfaceNotification: hasExactSurfaceNotification ?? hasUnreadNotification(panelId: panelId),
            hasJournalAttention: journalByPanel[panelId]?.paintsAttention == true,
            derivedActivity: derivedActivityByPanel[panelId],
            isCold: coldAgentSurfaceIds.contains(panelId),
            terminalType: terminalKind ?? surfaceActivityTerminalKind(panelId: panelId),
            flagged: attention.isFlagged,
            suppressed: attention.suppressed
        )
    }

    func resolvedSurfacePanelActivityPresentation(
        panelId: UUID,
        activityState: BonsplitTabActivityState?
    ) -> BonsplitTabActivityPresentation? {
        let attention = attentionSnapshot(panelId: panelId)
        let help = resolvedAgentActivityHelp(
            panelId: panelId,
            activityState: activityState
        )
        guard help != nil || attention.isFlagged || attention.suppressed else {
            return nil
        }
        return BonsplitTabActivityPresentation(
            colorOverrideHex: Self.activityColorOverrideHex(
                isFlagged: attention.isFlagged,
                promptCacheExpired: help?.promptCacheExpired == true,
                lightBackground: bonsplitController.configuration.appearance.chromeColors.backgroundHex
                    .flatMap { NSColor(hex: $0) }?.isLightColor ?? false,
                flagKind: attention.flagKind,
                usageLimited: help?.usageLimited == true,
                states: themeStatePalette
            ),
            motion: attention.isFlagged
                ? (activityState == .waiting ? .binaryFlash : .breathe)
                : nil,
            alternateCoreColorHex: attention.isFlagged && activityState == .waiting
                ? "#FFFFFF"
                : nil,
            suppressesDefaultMotion: attention.isFlagged || attention.suppressed,
            accessibilityValue: help?.accessibilityValue,
            help: help?.help,
            lineageDepth: attention.delegated ? delegationDepth(panelId: panelId) : nil
        )
    }

    func resolvedAgentActivityHelp(
        panelId: UUID,
        activityState: BonsplitTabActivityState?
    ) -> AgentActivityHelpProjection? {
        let attention = attentionSnapshot(panelId: panelId)
        let state: WorkspacePulseState
        switch activityState {
        case .waiting: state = .waiting
        case .running: state = .working
        case .idle: state = .idle
        case .cold: state = .cold
        case nil:
            guard attention.delegated else { return nil }
            state = .idle
        }
        let lastActivityAt = PanelActivityTracker.shared.lastActivity(
            for: panelId.uuidString
        )
        let waitingStartedAt = state == .waiting
            ? AppDelegate.shared?.notificationStore?.unreadNotificationCreatedAt(
                forWorkspaceId: id,
                surfaceId: panelId
            )
            : nil
        return AgentActivityHelpProjection.project(
            state: state,
            lastActivityAt: lastActivityAt,
            waitingStartedAt: waitingStartedAt,
            coldAfterSeconds: SidebarAgentColdSettings.thresholdSeconds(),
            flagReason: attention.flagReason,
            flagKind: attention.flagKind,
            flagRaisedAt: attention.flagRaisedAt,
            suppressed: attention.suppressed,
            delegationLabel: delegationLabel(panelId: panelId),
            journal: journalByPanel[panelId],
            promptCache: state == .cold || state == .waiting
                ? PromptCacheSources.observation(forPanel: panelId)
                : nil
        )
    }

    /// Relationship text shared by the activity tooltip and panel sheet. Kept
    /// separate so the family-tree child row can take this slot when no owner
    /// delegation is active.
    func delegationLabel(panelId: UUID) -> String? {
        let attention = attentionSnapshot(panelId: panelId)
        guard attention.delegated else { return nil }
        return Self.delegationLabel(
            ownerTitle: delegationOwnerTitlesByPanel[panelId],
            depth: delegationDepth(panelId: panelId)
        )
    }

    /// The mark draws at most two lineage rules, so a deeper delegate states
    /// its true depth in words.
    nonisolated static func delegationLabel(ownerTitle: String?, depth: Int) -> String {
        let showsDepth = depth > BonsplitActivityMarkLineage.maximumDisplayedDepth
        switch (ownerTitle, showsDepth) {
        case (nil, false):
            return String(localized: "surface.activity.delegate", defaultValue: "Delegate")
        case (let title?, false):
            return String(
                localized: "surface.activity.delegateOf",
                defaultValue: "Delegate of \(title)"
            )
        case (nil, true):
            return String(
                localized: "surface.activity.delegateDepth",
                defaultValue: "Delegate, depth \(depth)"
            )
        case (let title?, true):
            return String(
                localized: "surface.activity.delegateOfDepth",
                defaultValue: "Delegate of \(title), depth \(depth)"
            )
        }
    }

    func panelActivityDetailsSnapshot(
        panelId: UUID
    ) -> PanelActivityDetailsSnapshot {
        let activityState = resolvedSurfacePanelActivityState(panelId: panelId)
        let activityHelp = resolvedAgentActivityHelp(
            panelId: panelId,
            activityState: activityState
        )
        return PanelActivityDetailsSnapshot(
            activityHelp: activityHelp,
            createdAt: panels[panelId]?.createdAt,
            lastActivityAt: activityHelp?.lastActivityAt
                ?? PanelActivityTracker.shared.lastActivity(for: panelId.uuidString),
            lastSeenAt: PanelSeenTracker.shared.storedLastSeenAt(panelId: panelId),
            isBeingSeen: PanelSeenTracker.shared.isBeingSeen(panelId: panelId)
        )
    }

    func syncSurfacePanelActivityStateForPanel(
        _ panelId: UUID,
        hasExactSurfaceNotification: Bool? = nil
    ) {
        guard let bonsplitTabId = bonsplitTabIdFromTabId(panelId),
              let existing = bonsplitController.tab(bonsplitTabId) else { return }
        let hasExact = hasExactSurfaceNotification ?? hasUnreadNotification(panelId: panelId)
        let activityState = resolvedSurfacePanelActivityState(
            panelId: panelId,
            hasExactSurfaceNotification: hasExact
        )
        let activityPresentation = resolvedSurfacePanelActivityPresentation(
            panelId: panelId,
            activityState: activityState
        )
        let shouldShowLegacyUnread = manualUnreadPanelIds.contains(panelId)
        recordPanelSheetStatusTransition(panelId: panelId, activity: activityState)
        syncSurfacePanelDetailForPanel(panelId)
        guard existing.activityState != activityState
            || existing.activityPresentation != activityPresentation
            || existing.showsNotificationBadge != shouldShowLegacyUnread else { return }
        bonsplitController.updateTab(
            bonsplitTabId,
            showsNotificationBadge: shouldShowLegacyUnread,
            activityState: .some(activityState),
            activityPresentation: .some(activityPresentation)
        )
    }

    func syncSurfacePanelActivityStates() {
        for panelId in bonsplitTabIdToTabId.values {
            syncSurfacePanelActivityStateForPanel(panelId)
        }
    }

    private func syncUnreadBadgeStateForPanel(_ panelId: UUID) {
        syncSurfacePanelActivityStateForPanel(panelId)
    }

    private func normalizePinnedPanels(in paneId: PaneID) {
        guard !isNormalizingPinnedPanelOrder else { return }
        isNormalizingPinnedPanelOrder = true
        defer { isNormalizingPinnedPanelOrder = false }

        let bonsplitTabs = bonsplitController.tabs(inPane: paneId)
        let pinnedBonsplitTabs = bonsplitTabs.filter { bonsplitTab in
            guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id) else { return false }
            return pinnedPanelIds.contains(panelId)
        }
        let unpinnedBonsplitTabs = bonsplitTabs.filter { bonsplitTab in
            guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id) else { return true }
            return !pinnedPanelIds.contains(panelId)
        }
        let desiredOrder = pinnedBonsplitTabs + unpinnedBonsplitTabs

        for (index, desiredTab) in desiredOrder.enumerated() {
            let currentBonsplitTabs = bonsplitController.tabs(inPane: paneId)
            guard let currentIndex = currentBonsplitTabs.firstIndex(where: { $0.id == desiredTab.id }) else { continue }
            if currentIndex != index {
                _ = bonsplitController.reorderTab(desiredTab.id, toIndex: index)
            }
        }
    }

    private func insertionIndexToRight(of anchorBonsplitTabId: TabID, inPane paneId: PaneID) -> Int {
        let bonsplitTabs = bonsplitController.tabs(inPane: paneId)
        guard let anchorIndex = bonsplitTabs.firstIndex(where: { $0.id == anchorBonsplitTabId }) else { return bonsplitTabs.count }
        let pinnedCount = bonsplitTabs.reduce(into: 0) { count, bonsplitTab in
            if let panelId = tabIdFromBonsplitTabId(bonsplitTab.id), pinnedPanelIds.contains(panelId) {
                count += 1
            }
        }
        let rawTarget = min(anchorIndex + 1, bonsplitTabs.count)
        return max(rawTarget, pinnedCount)
    }

    func setPanelCustomTitle(panelId: UUID, title: String?) {
        guard panels[panelId] != nil else { return }
        let previousResolvedTitle = resolvedPanelTitle(
            panelId: panelId,
            fallback: panelTitles[panelId] ?? panels[panelId]?.displayTitle ?? ""
        )
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let previous = panelCustomTitles[panelId]
        if trimmed.isEmpty {
            if previous != nil {
                panelCustomTitles.removeValue(forKey: panelId)
            }
            _ = try? PanelMetadataStore.shared.clearMetadata(
                workspaceId: id,
                surfaceId: panelId,
                keys: ["title"],
                source: .explicit
            )
        } else {
            if previous != trimmed {
                panelCustomTitles[panelId] = trimmed
            }
            _ = try? PanelMetadataStore.shared.setMetadata(
                workspaceId: id,
                surfaceId: panelId,
                partial: ["title": trimmed],
                mode: .merge,
                source: .explicit
            )
        }

        syncPanelTitleFromMetadata(panelId: panelId)
        // C11H-103: the terminal carries its title, so it comes home named.
        if panels[panelId] is TerminalPanel {
            HCOwnerLabelSync.shared.note(panelID: panelId, labels: [HCOwnerLabels.title: HCOwnerLabels.titleValue(trimmed)])
        }
        let currentResolvedTitle = resolvedPanelTitle(
            panelId: panelId,
            fallback: panelTitles[panelId] ?? panels[panelId]?.displayTitle ?? ""
        )
        if previousResolvedTitle != currentResolvedTitle {
            PanelAttentionService.shared.refreshDelegatePresentations(ownedBy: panelId)
        }
    }

    /// Set or clear the surface tab color for a panel. Pass nil or an empty/whitespace
    /// string to clear; otherwise the input is resolved to `#RRGGBB` via
    /// `WorkspaceColorSettings.resolvedColorHex` (hex or palette name). Invalid
    /// inputs are ignored (state unchanged) so callers can pass user input directly.
    ///
    /// `tabCustomColors` owns the tab color; the tab's canonical `color`
    /// metadata key mirrors it so `get-metadata` and the manifest read the same
    /// value. Callers applying a `color` metadata write pass
    /// `mirrorToMetadata: false` so the writer's source tier is kept.
    func setPanelCustomColor(panelId: UUID, color: String?, mirrorToMetadata: Bool = true) {
        guard panels[panelId] != nil else { return }
        let next: String?
        if let raw = color?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            guard let normalized = WorkspaceColorSettings.resolvedColorHex(raw) else { return }
            next = normalized
        } else {
            next = nil
        }
        let previous = panelCustomColors[panelId]
        guard previous != next else { return }
        if let next {
            panelCustomColors[panelId] = next
        } else {
            panelCustomColors.removeValue(forKey: panelId)
        }
        if let bonsplitTabId = bonsplitTabIdFromTabId(panelId) {
            bonsplitController.updateTab(bonsplitTabId, customColorHex: .some(next))
        }
        if mirrorToMetadata {
            mirrorPanelColorToMetadata(panelId: panelId)
        }
    }

    /// Write the live tab color into the tab's `color` metadata key (or clear
    /// it) when the two disagree. Explicit tier: every caller is an operator
    /// action or a restore of one.
    func mirrorPanelColorToMetadata(panelId: UUID) {
        let store = PanelMetadataStore.shared
        let live = panelCustomColors[panelId]
        let stored = store.metadataValue(workspaceId: id, surfaceId: panelId, key: MetadataKey.color) as? String
        guard live != stored else { return }
        if let live {
            store.setInternal(
                workspaceId: id,
                surfaceId: panelId,
                key: MetadataKey.color,
                value: live,
                source: .explicit
            )
        } else {
            _ = try? store.clearMetadata(
                workspaceId: id,
                surfaceId: panelId,
                keys: [MetadataKey.color],
                source: .explicit
            )
        }
    }

    /// Apply the tab's `color` metadata to the live tab color after a metadata
    /// write (set_metadata / clear_metadata).
    func syncPanelColorFromMetadata(panelId: UUID) {
        let stored = PanelMetadataStore.shared
            .metadataValue(workspaceId: id, surfaceId: panelId, key: MetadataKey.color) as? String
        setPanelCustomColor(panelId: panelId, color: stored, mirrorToMetadata: false)
    }

    /// Push the tab's `icon` metadata into its tab-strip badge.
    func syncPanelIconFromMetadata(panelId: UUID) {
        guard let bonsplitTabId = bonsplitTabIdFromTabId(panelId) else { return }
        let raw = PanelMetadataStore.shared
            .metadataValue(workspaceId: id, surfaceId: panelId, key: MetadataKey.icon) as? String
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let glyph = (trimmed?.isEmpty ?? true) ? nil : trimmed
        guard bonsplitController.tab(bonsplitTabId)?.badgeGlyph != glyph else { return }
        bonsplitController.updateTab(bonsplitTabId, badgeGlyph: .some(glyph))
    }

    /// Current tab-strip icon (`icon` metadata) for a panel, nil when unset.
    func panelIcon(panelId: UUID) -> String? {
        let raw = PanelMetadataStore.shared
            .metadataValue(workspaceId: id, surfaceId: panelId, key: MetadataKey.icon) as? String
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty ?? true) ? nil : trimmed
    }

    /// Returns the current normalized surface tab color for a panel, or nil if
    /// none is set.
    func panelCustomColor(panelId: UUID) -> String? {
        panelCustomColors[panelId]
    }

    func isPanelPinned(_ panelId: UUID) -> Bool {
        pinnedPanelIds.contains(panelId)
    }

    func panelKind(panelId: UUID) -> String? {
        guard let panel = panels[panelId] else { return nil }
        return panelKindName(for: panel)
    }

    func requestBackgroundTerminalSurfaceStartIfNeeded() {
        for terminalPanel in panels.values.compactMap({ $0 as? TerminalPanel }) {
            terminalPanel.surface.requestBackgroundSurfaceStartIfNeeded()
        }
    }

    @discardableResult
    func preloadTerminalPanelForDebugStress(
        bonsplitTabId: TabID,
        inPane paneId: PaneID
    ) -> TerminalPanel? {
        guard let panelId = tabIdFromBonsplitTabId(bonsplitTabId),
              let terminalPanel = panels[panelId] as? TerminalPanel else {
            return nil
        }

        debugStressPreloadSelectionDepth += 1
        defer { debugStressPreloadSelectionDepth -= 1 }
        let isVisibleSelection =
            bonsplitController.focusedPaneId == paneId &&
            bonsplitController.selectedTab(inPane: paneId)?.id == bonsplitTabId &&
            terminalPanel.surface.isViewInWindow &&
            terminalPanel.hostedView.superview != nil

        if isVisibleSelection {
            terminalPanel.requestViewReattach()
            scheduleTerminalGeometryReconcile()
        }
        terminalPanel.surface.requestBackgroundSurfaceStartIfNeeded()
        return terminalPanel
    }

    func scheduleDebugStressTerminalGeometryReconcile() {
        scheduleTerminalGeometryReconcile()
    }

    func hasLoadedTerminalSurface() -> Bool {
        let terminalPanels = panels.values.compactMap { $0 as? TerminalPanel }
        guard !terminalPanels.isEmpty else { return true }
        return terminalPanels.contains { $0.surface.surface != nil }
    }

    func panelTitle(panelId: UUID) -> String? {
        guard let panel = panels[panelId] else { return nil }
        let fallback = panelTitles[panelId] ?? panel.displayTitle
        return resolvedPanelTitle(panelId: panelId, fallback: fallback)
    }

    func setPanelPinned(panelId: UUID, pinned: Bool) {
        guard panels[panelId] != nil else { return }
        let wasPinned = pinnedPanelIds.contains(panelId)
        guard wasPinned != pinned else { return }
        if pinned {
            pinnedPanelIds.insert(panelId)
        } else {
            pinnedPanelIds.remove(panelId)
        }

        guard let bonsplitTabId = bonsplitTabIdFromTabId(panelId),
              let paneId = paneId(forPanelId: panelId) else { return }
        bonsplitController.updateTab(bonsplitTabId, isPinned: pinned)
        normalizePinnedPanels(in: paneId)
    }

    func markPanelUnread(_ panelId: UUID) {
        guard panels[panelId] != nil else { return }
        guard manualUnreadPanelIds.insert(panelId).inserted else { return }
        manualUnreadMarkedAt[panelId] = Date()
        syncUnreadBadgeStateForPanel(panelId)
    }

    func markPanelRead(_ panelId: UUID) {
        guard panels[panelId] != nil else { return }
        AppDelegate.shared?.notificationStore?.markRead(forWorkspaceId: id, surfaceId: panelId)
        clearManualUnread(panelId: panelId)
    }

    func clearManualUnread(panelId: UUID) {
        let didRemoveUnread = manualUnreadPanelIds.remove(panelId) != nil
        manualUnreadMarkedAt.removeValue(forKey: panelId)
        guard didRemoveUnread else { return }
        syncUnreadBadgeStateForPanel(panelId)
    }

    static func shouldClearManualUnread(
        previousFocusedPanelId: UUID?,
        nextFocusedPanelId: UUID,
        isManuallyUnread: Bool,
        markedAt: Date?,
        now: Date = Date(),
        samePanelGraceInterval: TimeInterval = manualUnreadFocusGraceInterval
    ) -> Bool {
        guard isManuallyUnread else { return false }

        if let previousFocusedPanelId, previousFocusedPanelId != nextFocusedPanelId {
            return true
        }

        guard let markedAt else { return true }
        return now.timeIntervalSince(markedAt) >= samePanelGraceInterval
    }

    static func shouldShowUnreadIndicator(hasUnreadNotification: Bool, isManuallyUnread: Bool) -> Bool {
        hasUnreadNotification || isManuallyUnread
    }

    // MARK: - Title Management

    /// The name an unnamed workspace shows: "Workspace N", where N is its
    /// `workspace:N` ref, the same number as "WS N" on its sidebar card.
    static func numberedDefaultTitle(ordinal: Int) -> String {
        String.localizedStringWithFormat(
            String(localized: "workspace.defaultTitle", defaultValue: "Workspace %lld"),
            Int64(ordinal)
        )
    }

    var hasCustomTitle: Bool {
        let trimmed = customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !trimmed.isEmpty
    }

    /// The name this workspace shows without a custom name: the same value
    /// `setCustomTitle` falls back to when it clears one.
    var automaticTitle: String {
        stableDefaultTitle ?? processTitle
    }

    func applyProcessTitle(_ title: String) {
        processTitle = title
        guard customTitle == nil, stableDefaultTitle == nil else { return }
        self.title = title
    }

    /// Set or clear the workspace color. Accepts `#RRGGBB` or a palette name
    /// (`WorkspaceColorSettings.resolvedColorHex`); nil or blank clears. An
    /// unresolvable value leaves the color unchanged and returns false.
    @discardableResult
    func setCustomColor(_ color: String?) -> Bool {
        let next: String?
        if let raw = color?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            guard let resolved = WorkspaceColorSettings.resolvedColorHex(raw) else { return false }
            next = resolved
        } else {
            next = nil
        }
        guard customColor != next else { return true }
        customColor = next
        customColorDidChange.send(next)
        return true
    }

    func setCustomTitle(_ title: String?, recordRename: Bool = true) {
        let prior = self.title
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            customTitle = nil
            self.title = stableDefaultTitle ?? processTitle
        } else {
            customTitle = trimmed
            self.title = trimmed
        }
        // Restoring persisted identity is not an operator rename.
        if recordRename {
            EventEmitter.shared.emitWorkspaceRenamed(workspace: id, title: self.title, prior: prior)
        }
    }

    /// Set or clear the stable root (socket `workspace.set_root`, the GUI
    /// affordance, creation). Either way auto-adoption is disarmed: a clear
    /// sticks, and a set root is never replaced by a shell report.
    func setRootDirectory(_ directory: String?) {
        rootDirectory = Self.normalizedRootDirectory(directory)
        rootAdoptionArmed = false
    }

    private func refreshMissionObservation() {
        missionBinding.setRoot(missionRoot)
    }

    /// Session restore: keep the persisted root. A rootless snapshot stays
    /// armed unless the operator had cleared the root (legacy snapshots carry
    /// no flag and count as armed).
    private func restoreRootDirectory(_ directory: String?, adoptionArmed: Bool?) {
        rootDirectory = Self.normalizedRootDirectory(directory)
        rootAdoptionArmed = rootDirectory == nil && (adoptionArmed ?? true)
    }

    /// C11-238: adopt a shell-reported cwd as the root of a rootless workspace.
    /// Called only for real shell reports (`TabManager.updateSurfaceDirectory`),
    /// never for restore writes or git probes. Only the focused surface counts;
    /// home and `/` are where a fresh shell lands, not a project, so adoption
    /// waits for the first other directory. Remote workspaces report remote
    /// paths and never adopt.
    @discardableResult
    func adoptReportedDirectoryAsRootIfNeeded(panelId: UUID, directory: String) -> Bool {
        guard rootAdoptionArmed, rootDirectory == nil, remoteConfiguration == nil else { return false }
        if let focusedPanelId, focusedPanelId != panelId { return false }
        guard let candidate = Self.normalizedRootDirectory(directory),
              !Self.isShellLandingDirectory(candidate) else { return false }
        rootDirectory = candidate
        rootAdoptionArmed = false
#if DEBUG
        dlog("workspace.root.adopt workspace=\(id.uuidString.prefix(5)) panel=\(panelId.uuidString.prefix(5)) root=\(candidate)")
#endif
        return true
    }

    /// True when the root is set and still an existing directory.
    var rootDirectoryExists: Bool {
        Self.usableRootDirectory(rootDirectory) != nil
    }

    /// The one missing-root rule: a root counts only while it is still an
    /// existing directory (worktree roots get pruned). Shared by the new-surface
    /// seam, the socket `agent.launch` resolver, and new-workspace placement.
    nonisolated static func usableRootDirectory(_ root: String?) -> String? {
        guard let root, isExistingDirectory(root) else { return nil }
        return root
    }

    nonisolated static func isExistingDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    nonisolated private static func isShellLandingDirectory(_ path: String) -> Bool {
        let home = NSString(string: FileManager.default.homeDirectoryForCurrentUser.path).standardizingPath
        return path == "/" || path == home
    }

    nonisolated private static func normalizedRootDirectory(_ directory: String?) -> String? {
        guard let trimmed = directory?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return NSString(string: trimmed).standardizingPath
    }

    /// Compatibility setter for operator UI fields. JSON callers use the store
    /// directly; this legacy string path retains its trim-and-clear behavior.
    func setOperatorMetadata(_ entries: [String: String]) {
        var values: [String: Any] = [:]
        var clears: [String] = []
        for (rawKey, rawValue) in entries {
            let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { continue }
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty { clears.append(key) } else { values[key] = value }
        }
        do {
            if !values.isEmpty {
                try WorkspaceMetadataStore.shared.setMetadata(workspaceId: id, partial: values)
            }
            if !clears.isEmpty {
                try WorkspaceMetadataStore.shared.clearMetadata(workspaceId: id, keys: clears)
            }
            refreshMetadataProjection()
        } catch {
            NSLog("workspace.metadata.write rejected workspace=%@ code=%@", id.uuidString,
                  WorkspaceMetadataStore.rejectionCategory(error))
        }
    }

    func setMetadataValues(_ entries: [String: PersistedJSONValue]) throws {
        try WorkspaceMetadataStore.shared.setMetadata(workspaceId: id,
            partial: PersistedMetadataBridge.decodeValues(entries))
        refreshMetadataProjection()
    }

    private func refreshMetadataProjection() {
        let strings = WorkspaceMetadataStore.shared.getMetadata(workspaceId: id).metadata.compactMapValues { $0 as? String }
        if metadata != strings { metadata = strings }
    }

    // MARK: - Directory Updates

    func updatePanelDirectory(panelId: UUID, directory: String) {
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if panelDirectories[panelId] != trimmed {
            panelDirectories[panelId] = trimmed
        }
        // Update current directory if this is the focused panel
        if panelId == focusedPanelId {
            if currentDirectory != trimmed { currentDirectory = trimmed }
            noteCurrentDirectorySource(panelId: panelId)
        }
    }

    /// A terminal whose output comes from another machine: its directory
    /// reports name paths there.
    func isRemoteTerminalPanel(_ panelId: UUID) -> Bool {
        hcRemoteStatusBindings[panelId] != nil || (panels[panelId] as? TerminalPanel)?.hcRemoteTarget != nil
    }

    /// C11-727: a terminal whose program runs on another machine: a linked
    /// machine's terminal or a `c11 ssh` session. A c11 link it prints
    /// follows only on Cmd-click.
    func terminalRunsOnAnotherMachine(_ panelId: UUID) -> Bool {
        isRemoteTerminalPanel(panelId) || activeRemoteTerminalSurfaceIds.contains(panelId)
            || (panels[panelId] as? TerminalPanel)?.surface.hasRunOnAnotherMachine == true
    }

    private func noteCurrentDirectorySource(panelId: UUID) {
        let remote = isRemoteTerminalPanel(panelId)
        if currentDirectoryIsRemoteReport != remote { currentDirectoryIsRemoteReport = remote }
    }

    /// C11H-363: the directory c11 may offer as a folder on this Mac (the
    /// titlebar's draggable folder icon, Open in Finder). Nil for a terminal
    /// on another machine, and for a workspace directory last taken from one:
    /// such a path was chosen there, and dragging it would hand over the
    /// local file of the same name.
    func localFolderDirectory() -> String? {
        if let focused = focusedPanelId {
            if isRemoteTerminalPanel(focused) { return nil }
            if let dir = panelDirectories[focused]?.trimmingCharacters(in: .whitespacesAndNewlines), !dir.isEmpty {
                return dir
            }
        }
        guard !currentDirectoryIsRemoteReport else { return nil }
        let dir = currentDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        return dir.isEmpty ? nil : dir
    }

    func updatePanelShellActivityState(panelId: UUID, state: PanelShellActivityState) {
        guard panels[panelId] != nil else { return }
        // C11H-196: every idle-prompt report, changed or not (an empty Return
        // or Ctrl-C redraws the prompt): the latest moment the prompt was empty.
        if state == .promptIdle { panelPromptIdleReportAt[panelId] = Date() }
        let previousState = panelShellActivityStates[panelId] ?? .unknown
        panelShellActivityStates[panelId] = state
        // C11H-238: a pending resume refused at typing time is retried at the
        // next idle prompt, a repeated report included. It no longer rides on
        // every inventory revision (`HCPanelRuntime.receiveInventory`).
        if state == .promptIdle, let terminal = panels[panelId] as? TerminalPanel,
           terminal.pendingHCConversationRecovery != nil {
            persistentLifecycleChanged(terminal)
        }
        guard previousState != state else { return }
        // Tab sheet `active` for plain terminals: a command starting or finishing.
        panelShellEdgeAt[panelId] = Date()
#if DEBUG
        dlog(
            "surface.shellState workspace=\(id.uuidString.prefix(5)) " +
            "panel=\(panelId.uuidString.prefix(5)) from=\(previousState.rawValue) to=\(state.rawValue)"
        )
#endif
        // A recipient returning to its prompt is the safe moment to inject any
        // blocks buffered while it was busy. Whatever agent ran in the tab has
        // exited, so its turn edges and agent-gated blocks no longer apply.
        // Shell-integration state is not reliable while an agent runs (a
        // launched agent's tab can read `promptIdle`), so the kernel decides:
        // only when the tab's agent no longer owns the terminal is it gone.
        if state == .promptIdle, !mailboxAgentOwnsTerminal(surfaceId: panelId) {
            mailboxStdinState.buffer.forgetAgent(surfaceId: panelId)
            flushBufferedMailboxStdin(surfaceId: panelId, trigger: .shellPrompt)
        }
        // TEL-3: feed the shell-activity transition into the derived-liveness
        // backend, which resolves it (with its own debounce/heuristics) back
        // into `derivedActivityBySurface` via `setDerivedActivity`.
        PanelLivenessDeriver.onShellActivityChanged(
            surfaceId: panelId,
            workspaceId: id,
            state: state,
            workspace: self
        )
    }

    // MARK: - TEL-4 Derived Activity

    /// TEL-4: main-actor setter for a surface's derived-liveness state. Passing
    /// `nil` removes the key (surface has no derived signal); any other value
    /// overwrites it. The enclosing type is `@MainActor`, so this publishes on
    /// the main actor. Cheap and I/O-free.
    func setDerivedActivity(_ state: SidebarActivityState?, forSurface surfaceId: UUID) {
        let changed: Bool
        if let state {
            if derivedActivityByPanel[surfaceId] != state {
                derivedActivityByPanel[surfaceId] = state
                changed = true
            } else {
                changed = false
            }
        } else if derivedActivityByPanel[surfaceId] != nil {
            derivedActivityByPanel.removeValue(forKey: surfaceId)
            changed = true
        } else {
            changed = false
        }
        if changed {
            syncSurfacePanelActivityStateForPanel(surfaceId)
        }
    }

    /// Update the live cold projection for one agent surface.
    /// `promptCacheExpired` is independent of cold: a waiting agent's cache
    /// expires too (text only), and a switch from dormancy to cache repaints.
    func setAgentCold(_ isCold: Bool, promptCacheExpired: Bool = false, forSurface surfaceId: UUID) {
        // Mutating a @Published set publishes even when the member is already
        // there or absent, and the 10 s detector sweep calls this for every
        // plain terminal. Touch a set only when its membership changes.
        var changed = false
        if coldAgentSurfaceIds.contains(surfaceId) != isCold {
            if isCold { coldAgentSurfaceIds.insert(surfaceId) } else { coldAgentSurfaceIds.remove(surfaceId) }
            changed = true
        }
        if promptCacheExpiredAgentIds.contains(surfaceId) != promptCacheExpired {
            if promptCacheExpired {
                promptCacheExpiredAgentIds.insert(surfaceId)
            } else {
                promptCacheExpiredAgentIds.remove(surfaceId)
            }
            changed = true
        }
        if changed {
            syncSurfacePanelActivityStateForPanel(surfaceId)
        }
    }

    /// Install the detector's current foreground-process classification.
    /// `"shell"` is authoritative evidence that the agent process exited;
    /// `"unknown"` is not, because an agent may temporarily foreground an
    /// unrecognized child command.
    func setDetectedTerminalType(_ terminalType: String?, forSurface surfaceId: UUID) {
        let normalized = terminalType?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = normalized?.isEmpty == false ? normalized : nil
        let previousKind = surfaceActivityTerminalKind(panelId: surfaceId)
        let changed: Bool
        if let value {
            if detectedTerminalTypesByPanel[surfaceId] != value {
                detectedTerminalTypesByPanel[surfaceId] = value
                changed = true
            } else {
                changed = false
            }
        } else {
            changed = detectedTerminalTypesByPanel.removeValue(forKey: surfaceId) != nil
        }
        if changed {
            syncSurfacePanelActivityStateForPanel(surfaceId)
            // The kind selects the composer reader and must match a native
            // registration. A route or idle edge that arrived while it was
            // wrong was refused, so look at held mail again now (C11-553).
            let kind = surfaceActivityTerminalKind(panelId: surfaceId)
            if kind != previousKind, AreaSizePolicy.isAgentKind(kind) {
                ringMailboxDoorbellIfStillBuffered(surfaceId: surfaceId)
                // C11H-445: mail that came while this panel read as a shell (a
                // launch at its startup shell, an agent typed into a shell)
                // was never queued; push is on for it now.
                rescanMailboxInboxForLateAgent(surfaceId: surfaceId)
            }
        }
    }

    /// TEL-4: workspace-level rollup of per-surface derived activity. `.working`
    /// if ANY surface is working, else `.idle` if any surface is idle, else
    /// `nil` when there are no derived signals at all.
    var aggregatedDerivedActivity: SidebarActivityState? {
        var sawIdle = false
        for state in derivedActivityByPanel.values {
            switch state {
            case .working:
                return .working
            case .idle:
                sawIdle = true
            }
        }
        return sawIdle ? .idle : nil
    }

    func panelNeedsConfirmClose(panelId: UUID, fallbackNeedsConfirmClose: Bool) -> Bool {
        // C11H-24 (Settled 10): closing an hc terminal always ends its session
        // and every job it started, idle prompt or not, so it always asks. One
        // kept after its session ended still asks (it may hold a recovery
        // offer), with the plain close copy.
        if closeHoldsHCSession(panelIds: [panelId]) { return true }
        if liveAgentDrawsShellPrompt(panelId: panelId) { return true }
        return Self.resolveCloseConfirmation(
            shellActivityState: panelShellActivityStates[panelId],
            fallbackNeedsConfirmClose: fallbackNeedsConfirmClose
        )
    }

    /// Whether a live agent here draws its prompt as a shell prompt. dsh's
    /// console marks its prompt row with OSC 133 so that Ghostty clears it on a
    /// resize; Ghostty then reports an idle shell, whose terminal closes
    /// without asking.
    func liveAgentDrawsShellPrompt(panelId: UUID) -> Bool {
        guard surfaceActivityTerminalKind(panelId: panelId) == "dsh",
              let terminal = panels[panelId] as? TerminalPanel, terminal.surface.hasLiveProcess() else { return false }
        return Self.agentHoldsShellPrompt(
            ownsTerminal: mailboxAgentOwnsTerminal(surfaceId: panelId),
            shellActivityState: panelShellActivityStates[panelId]
        )
    }

    /// The kernel's word that the agent is in the foreground settles it. Without
    /// it (no turn report has named the process yet), only the shell's own
    /// report of a prompt says the agent is gone.
    nonisolated static func agentHoldsShellPrompt(
        ownsTerminal: Bool,
        shellActivityState: PanelShellActivityState?
    ) -> Bool {
        ownsTerminal || shellActivityState != .promptIdle
    }

    /// Whether a close Ghostty itself asks for (its close keybind) is confirmed first.
    func ghosttyCloseNeedsConfirm(panelId: UUID, ghosttyNeedsConfirm: Bool) -> Bool {
        ghosttyNeedsConfirm || liveAgentDrawsShellPrompt(panelId: panelId)
    }

    func updatePanelGitBranch(panelId: UUID, branch: String, isDirty: Bool) {
        let state = SidebarGitBranchState(branch: branch, isDirty: isDirty)
        let existing = panelGitBranches[panelId]
        let branchChanged = existing?.branch != nil && existing?.branch != branch
        if existing?.branch != branch || existing?.isDirty != isDirty {
            panelGitBranches[panelId] = state
        }
        if branchChanged {
            panelPullRequests.removeValue(forKey: panelId)
            if panelId == focusedPanelId {
                pullRequest = nil
            }
        }
        if panelId == focusedPanelId {
            gitBranch = state
        }
    }

    func clearPanelGitBranch(panelId: UUID) {
        panelGitBranches.removeValue(forKey: panelId)
        panelPullRequests.removeValue(forKey: panelId)
        if panelId == focusedPanelId {
            gitBranch = nil
            pullRequest = nil
        }
    }

    /// C11-104 — write the resolved worktree+branch chip context for a
    /// panel. Nil means "not a git directory"; we still write the nil
    /// entry so the sidebar can render the absence (no chips) instead
    /// of a stale prior value.
    func updatePanelGitContext(panelId: UUID, context: ResolvedGitContext?) {
        // Flatten the subscript's outer optional so "missing key" and
        // "key present with nil value" compare identically.
        let prior: ResolvedGitContext? = panelGitContexts[panelId] ?? nil
        if prior == context { return }
        panelGitContexts[panelId] = context
    }

    func clearPanelGitContext(panelId: UUID) {
        panelGitContexts.removeValue(forKey: panelId)
    }

    func updatePanelPullRequest(
        panelId: UUID,
        number: Int,
        label: String,
        url: URL,
        status: SidebarPullRequestStatus,
        branch: String? = nil,
        checks: SidebarPullRequestChecksStatus? = nil
    ) {
        let existing = panelPullRequests[panelId]
        let normalizedBranch = normalizedSidebarBranchName(branch)
        let currentPanelBranch = normalizedSidebarBranchName(panelGitBranches[panelId]?.branch)
        let resolvedBranch: String? = {
            if let normalizedBranch {
                return normalizedBranch
            }
            if let currentPanelBranch {
                return currentPanelBranch
            }
            guard let existing,
                  existing.number == number,
                  existing.label == label,
                  existing.url == url,
                  existing.status == status else {
                return nil
            }
            return existing.branch
        }()
        let resolvedChecks: SidebarPullRequestChecksStatus? = {
            if let checks {
                return checks
            }
            guard let existing,
                  existing.number == number,
                  existing.label == label,
                  existing.url == url,
                  existing.status == status else {
                return nil
            }
            return existing.checks
        }()
        let state = SidebarPullRequestState(
            number: number,
            label: label,
            url: url,
            status: status,
            branch: resolvedBranch,
            checks: resolvedChecks
        )
        if existing != state {
            panelPullRequests[panelId] = state
        }
        if panelId == focusedPanelId {
            pullRequest = state
        }
    }

    func clearPanelPullRequest(panelId: UUID) {
        panelPullRequests.removeValue(forKey: panelId)
        if panelId == focusedPanelId {
            pullRequest = nil
        }
    }

    func resetSidebarContext(reason: String = "unspecified") {
        statusEntries.removeAll()
        clearAgentPIDs()
        logEntries.removeAll()
        progress = nil
        gitBranch = nil
        panelGitBranches.removeAll()
        panelGitContexts.removeAll()
        pullRequest = nil
        panelPullRequests.removeAll()
        panelListeningPorts.removeAll()
        listeningPorts.removeAll()
        metadataBlocks.removeAll()
        resetBrowserPanelsForContextChange(reason: reason)
    }

    func resetBrowserPanelsForContextChange(reason: String) {
        let browserPanels = panels.values.compactMap { $0 as? BrowserPanel }
        guard !browserPanels.isEmpty else { return }

#if DEBUG
        dlog(
            "workspace.contextReset.browserPanels workspace=\(id.uuidString.prefix(5)) " +
            "reason=\(reason) count=\(browserPanels.count)"
        )
#endif

        for browserPanel in browserPanels {
            browserPanel.resetForWorkspaceContextChange(reason: reason)
            let nextTitle = browserPanel.displayTitle
            _ = updatePanelTitle(panelId: browserPanel.id, title: nextTitle)

            guard let bonsplitTabId = bonsplitTabIdFromTabId(browserPanel.id),
                  let existing = bonsplitController.tab(bonsplitTabId) else {
                continue
            }

            let faviconUpdate: Data?? = existing.iconImageData == nil ? nil : .some(nil)
            let loadingUpdate: Bool? = existing.isLoading ? false : nil

            guard faviconUpdate != nil || loadingUpdate != nil else {
                continue
            }

            bonsplitController.updateTab(
                bonsplitTabId,
                iconImageData: faviconUpdate,
                hasCustomTitle: panelCustomTitles[browserPanel.id] != nil,
                isLoading: loadingUpdate
            )
        }
    }

    @discardableResult
    func updatePanelTitle(panelId: UUID, title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let previousResolvedTitle = resolvedPanelTitle(
            panelId: panelId,
            fallback: panelTitles[panelId] ?? panels[panelId]?.displayTitle ?? ""
        )
        var didMutate = false

        if panelTitles[panelId] != trimmed {
            panelTitles[panelId] = trimmed
            didMutate = true
        }

        // Update bonsplit tab title only when this panel's title changed.
        if didMutate,
           let bonsplitTabId = bonsplitTabIdFromTabId(panelId),
           let panel = panels[panelId] {
            let baseTitle = panelTitles[panelId] ?? panel.displayTitle
            let resolvedTitle = resolvedPanelTitle(panelId: panelId, fallback: baseTitle)
            bonsplitController.updateTab(
                bonsplitTabId,
                title: TitleFormatting.sidebarLabel(from: resolvedTitle),
                hasCustomTitle: panelCustomTitles[panelId] != nil,
                detail: panelDetailReplacingTitle(bonsplitTabId: bonsplitTabId, with: resolvedTitle)
            )
            // [TextBox] Keep TerminalPanel.title in sync so TextBox key
            // routing can detect running apps (Claude Code, Codex) via
            // the title regex when `SurfaceMetadataStore.terminal_type`
            // has not yet been classified. See plan §4.4 (title-sync hook).
            if let terminalPanel = panel as? TerminalPanel {
                terminalPanel.updateTitle(trimmed)
            }
        }

        // If this is the only panel and no custom/default title, update workspace title.
        // Stable default workspace names keep the process title as secondary surface state.
        if panels.count == 1, customTitle == nil {
            if stableDefaultTitle == nil, self.title != trimmed {
                self.title = trimmed
                didMutate = true
            }
            if processTitle != trimmed {
                processTitle = trimmed
            }
        }

        let resolvedTitle = resolvedPanelTitle(
            panelId: panelId,
            fallback: panelTitles[panelId] ?? panels[panelId]?.displayTitle ?? ""
        )
        if previousResolvedTitle != resolvedTitle {
            PanelAttentionService.shared.refreshDelegatePresentations(ownedBy: panelId)
        }

        return didMutate
    }

    // MARK: - [TextBox] TextBox Input toggle (plan §4.4)

    /// Toggle the TextBox Input for this workspace's terminal panels.
    ///
    /// `scope` decides whether we operate on the focused panel only or
    /// on every terminal panel in this workspace (§8 Q9 locked:
    /// "current workspace"). Behavior within each panel depends on the
    /// user's `TextBoxInputSettings.shortcutBehavior`:
    ///
    /// - `.toggleDisplay`: flip `panel.isTextBoxActive` (show ⇄ hide).
    /// - `.toggleFocus`: keep the TextBox visible, swap first responder
    ///   between the InputTextView and the terminal surface.
    ///
    /// Focus changes are dispatched with `DispatchQueue.main.async` to
    /// avoid reentering first-responder machinery mid-event.
    func toggleTextBoxMode(_ scope: TextBoxToggleTarget) {
        let terminalPanels = panels.values.compactMap { $0 as? TerminalPanel }
        guard !terminalPanels.isEmpty else { return }

        let behavior = TextBoxInputSettings.shortcutBehavior()
        let targets: [TerminalPanel]

        switch scope {
        case .all:
            targets = terminalPanels
        case .active:
            if let focusedId = focusedPanelIdForTextBoxToggle(),
               let panel = panels[focusedId] as? TerminalPanel {
                targets = [panel]
            } else {
                targets = terminalPanels
            }
        }

        switch behavior {
        case .toggleDisplay:
            let shouldShow = !targets.allSatisfy { $0.isTextBoxActive }
            for panel in targets {
                panel.isTextBoxActive = shouldShow
            }
            if shouldShow {
                focusInputTextView(in: targets, retriesRemaining: 4)
            }
        case .toggleFocus:
            // Keep the box visible; swap focus between TextBox and terminal.
            let wasAllVisible = targets.allSatisfy { $0.isTextBoxActive }
            for panel in targets where !panel.isTextBoxActive {
                panel.isTextBoxActive = true
            }
            if !wasAllVisible {
                // First press summoned the TextBox from hidden — focus it, don't
                // swap back to the terminal (the InputTextView may not be mounted
                // yet, so retry briefly until SwiftUI wires it up).
                focusInputTextView(in: targets, retriesRemaining: 4)
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if let active = self.firstResponderTextBox() {
                        // Focus is in a TextBox — move it back to that panel's terminal.
                        let panel = targets.first { $0.inputTextView === active }
                            ?? terminalPanels.first { $0.inputTextView === active }
                        panel?.surface.focusTerminalView()
                    } else {
                        // Focus is in the terminal (or elsewhere) — move it into the TextBox.
                        guard let firstTarget = targets.first,
                              let view = firstTarget.inputTextView else { return }
                        view.window?.makeFirstResponder(view)
                    }
                }
            }
        }
    }

    /// Move first responder into the first target panel's InputTextView, retrying
    /// briefly if SwiftUI has not yet mounted the container. Used after showing
    /// the TextBox from hidden, where `inputTextView` is nil until the next
    /// render pass wires it up via `onInputTextViewCreated`.
    private func focusInputTextView(in targets: [TerminalPanel], retriesRemaining: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.firstResponderTextBox() != nil { return }
            if let firstTarget = targets.first, let view = firstTarget.inputTextView {
                view.window?.makeFirstResponder(view)
                return
            }
            if retriesRemaining > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                    self?.focusInputTextView(in: targets, retriesRemaining: retriesRemaining - 1)
                }
            }
        }
    }

    /// Returns the focused panel ID if it belongs to this workspace and
    /// is a TerminalPanel. Resolved by walking the current main window's
    /// first responder back to a GhosttyNSView, matching the pattern used
    /// by `AppDelegate.focusedTerminalShortcutContext`.
    private func focusedPanelIdForTextBoxToggle() -> UUID? {
        let targetWindow = NSApp.keyWindow ?? NSApp.mainWindow
        guard let responder = targetWindow?.firstResponder else { return nil }
        // If the first responder is an InputTextView, walk its panel back via inputTextView.
        if let inputView = responder as? InputTextView {
            for (panelId, panel) in panels {
                if let terminalPanel = panel as? TerminalPanel,
                   terminalPanel.inputTextView === inputView {
                    return panelId
                }
            }
            return nil
        }
        // Otherwise try the terminal surface responder chain.
        var node: NSResponder? = responder
        while let current = node {
            if let view = current as? NSView,
               let surfaceView = view as? GhosttyNSView,
               let surfaceId = surfaceView.terminalSurface?.id,
               panels[surfaceId] is TerminalPanel {
                return surfaceId
            }
            node = current.nextResponder
        }
        return nil
    }

    /// Returns the InputTextView currently holding first responder in
    /// this workspace's key window, if any.
    private func firstResponderTextBox() -> InputTextView? {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        return window?.firstResponder as? InputTextView
    }

    // MARK: - M7 title bar integration

    /// Write a panel title through the metadata store and sync the tab only
    /// when that write applies. Live OSC titles call this with `.osc`.
    /// `set-title` is the same two steps with `.explicit`: the store write,
    /// then `syncPanelTitleFromMetadata` only if the write applied. A lower
    /// source does not replace an explicit title, and the tab stays.
    @discardableResult
    func applyMetadataTitle(panelId: UUID, title: String, source: MetadataSource) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let applied: Bool
        if trimmed.isEmpty {
            applied = (try? PanelMetadataStore.shared.clearMetadata(
                workspaceId: id,
                surfaceId: panelId,
                keys: ["title"],
                source: source
            ))?.applied["title"] ?? false
        } else {
            applied = (try? PanelMetadataStore.shared.setMetadata(
                workspaceId: id,
                surfaceId: panelId,
                partial: ["title": trimmed],
                mode: .merge,
                source: source
            ))?.applied["title"] ?? false
        }
        guard applied else { return false }
        syncPanelTitleFromMetadata(panelId: panelId)
        return true
    }

    /// The bonsplit tab label `syncPanelTitleFromMetadata` last wrote.
    func displayedTabTitle(panelId: UUID) -> String? {
        guard let bonsplitTabId = bonsplitTabIdFromTabId(panelId) else { return nil }
        return bonsplitController.tab(bonsplitTabId)?.title
    }

    /// Apply `title` from the M2 metadata blob into `panelTitles` render cache
    /// and propagate it into bonsplit + workspace title mirrors.
    /// Safe to call on main thread; expected call path: after a `set_metadata`
    /// that touched `title`.
    func syncPanelTitleFromMetadata(panelId: UUID) {
        let previousResolvedTitle = resolvedPanelTitle(
            panelId: panelId,
            fallback: panelTitles[panelId] ?? panels[panelId]?.displayTitle ?? ""
        )
        let resolvedTitle: String
        let metadataTitle = PanelMetadataStore.shared
            .getMetadata(workspaceId: id, surfaceId: panelId)
            .metadata[MetadataKey.title] as? String
        if let meta = metadataTitle,
           !meta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedTitle = meta
        } else if let fallback = panels[panelId]?.displayTitle {
            resolvedTitle = fallback
        } else {
            return
        }

        let trimmed = resolvedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, panelTitles[panelId] != trimmed {
            panelTitles[panelId] = trimmed
        }

        if let bonsplitTabId = bonsplitTabIdFromTabId(panelId),
           let panel = panels[panelId] {
            let baseTitle = panelTitles[panelId] ?? panel.displayTitle
            let sidebarLabel = TitleFormatting.sidebarLabel(from: resolvedPanelTitle(panelId: panelId, fallback: baseTitle))
            bonsplitController.updateTab(
                bonsplitTabId,
                title: sidebarLabel,
                hasCustomTitle: panelCustomTitles[panelId] != nil,
                detail: panelDetailReplacingTitle(
                    bonsplitTabId: bonsplitTabId,
                    with: resolvedPanelTitle(panelId: panelId, fallback: baseTitle)
                )
            )
        }

        if panels.count == 1, customTitle == nil {
            if processTitle != trimmed {
                processTitle = trimmed
            }
            if stableDefaultTitle == nil, self.title != trimmed {
                self.title = trimmed
            }
        }

        let currentResolvedTitle = resolvedPanelTitle(
            panelId: panelId,
            fallback: panelTitles[panelId] ?? panels[panelId]?.displayTitle ?? ""
        )
        if previousResolvedTitle != currentResolvedTitle {
            PanelAttentionService.shared.refreshDelegatePresentations(ownedBy: panelId)
        }
    }

    /// Auto-expand the title bar when a description transitions from empty → non-empty,
    /// unless the user has explicitly collapsed this surface in the current session.
    func maybeAutoExpandTitleBar(panelId: UUID) {
        guard !titleBarUserCollapsed.contains(panelId) else { return }
        if titleBarCollapsed[panelId] != false {
            titleBarCollapsed[panelId] = false
        }
    }

    /// Record the chip for one panel from a lifecycle value. Does not subscribe
    /// to hc. Callers on the main thread publish immediately; others hop
    /// asynchronously and never block on this store.
    func noteSessionLifecycle(
        panelId: UUID,
        lifecycle: HCLifecycle,
        persistence: HCPersistence,
        machineName: String?,
        isLocal: Bool = false
    ) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.noteSessionLifecycle(
                    panelId: panelId,
                    lifecycle: lifecycle,
                    persistence: persistence,
                    machineName: machineName,
                    isLocal: isLocal
                )
            }
            return
        }
        let next = SessionPlacement.make(
            lifecycle: lifecycle,
            persistence: persistence,
            machineName: machineName,
            isLocal: isLocal
        )
        guard sessionPlacements[panelId] != next else { return }
        if let next {
            sessionPlacements[panelId] = next
        } else {
            sessionPlacements.removeValue(forKey: panelId)
        }
    }

    /// Ticket 12: a terminal on another machine binds its remote status (the
    /// chip, foreground and agent status) as soon as its hc lifecycle names an
    /// exact key: live, or unresolved with a known key (a restored studio panel
    /// whose line is down reads "Studio, Reconnecting"). Local panels never bind.
    /// Link loss and reattach keep the binding; panel removal drops it.
    /// Ticket 12: the machine and folder a terminal split from `sourcePanelId`
    /// runs in: that terminal's machine and current remote folder, or nil
    /// (this Mac) when the source is local or not a terminal.
    func hcSplitTarget(from sourcePanelId: UUID?, explicitCwd: String? = nil) -> HCRemoteTarget? {
        HCMachineTarget.placement(request: .inherit, explicitCwd: explicitCwd,
            source: sourcePanelId.flatMap { (panels[$0] as? TerminalPanel)?.surface.hcRemoteSource })
    }

    /// C11H-391 (NB3): why the last terminal creation on another machine was
    /// refused up front (read by the socket right after a nil return).
    private(set) var lastHCRemoteRefusal: HCMachineTargetError?

    /// C11H-391 (NB3): a split of a remote terminal (`.inherit`) or a named
    /// machine (`.on`) opens through the link a new terminal there uses (usable
    /// wins: the links session's link of the same name when there is one, as
    /// `HCShardPool.creationTarget` routes it). When that link is unusable the
    /// creation is refused before any panel exists, never left blank. A
    /// restored panel (`.restored`) reattaches and is never refused here; a
    /// workspace apply's remote leaf (`.planned`) is new, and is (C11H-396).
    static func hcRemoteRefusal(_ request: HCMachineRequest, target: HCRemoteTarget?,
                                unusable: Set<String>) -> HCMachineTargetError? {
        guard let target else { return nil }
        switch request {
        case .inherit, .on, .planned: return unusable.contains(target.machine) ? .linkUnusable(target.machine) : nil
        case .local, .restored: return nil
        }
    }

    /// C11H-391: why a new terminal on `source`'s machine (a split of it, a
    /// panel beside it) is refused up front; nil when it may open, or when
    /// `source` runs on this Mac.
    func hcSplitRefusal(from source: UUID?, explicitCwd: String? = nil) -> HCMachineTargetError? {
        Self.hcRemoteRefusal(.inherit, target: hcSplitTarget(from: source, explicitCwd: explicitCwd),
                             unusable: MachinePicker.liveUnusable())
    }

    /// C11H-396: tells the operator why their split or move made nothing
    /// (`lastHCRemoteRefusal`): a beep, and the refusal's message over the
    /// panel it came from, worded as the CLI and the machine picker word it.
    /// A refusal made for a socket request (an agent's `panel.drag_to_split`,
    /// `new-split`) is the agent's error to read: the operator's Mac stays quiet.
    func tellOperatorWhyHCRefused(from source: UUID?) {
        guard let refusal = lastHCRemoteRefusal, SocketCommandContext.current == nil else { return }
        if let hcRefusalPresenterOverride { return hcRefusalPresenterOverride(refusal, source) }
        NSSound.beep()
        let anchorView = (source.flatMap { panels[$0] } as? TerminalPanel)?.hostedView
        HCRefusalNotice.shared.show(refusal.message, anchor: anchorView.flatMap(C11TipCenter.hostedViewAnchor)
            ?? C11TipCenter.windowAnchor(anchorView?.window ?? NSApp.keyWindow))
    }

    /// Tests: receives what `tellOperatorWhyHCRefused` would show, and the panel it would hang from.
    var hcRefusalPresenterOverride: ((HCMachineTargetError, UUID?) -> Void)?

    func followHCRemoteStatus(_ panel: TerminalPanel) {
        guard let target = panel.hcRemoteTarget, let runtime = panel.surface.hcSession else { return }
        followHCRemoteStatus(panelID: panel.id, target: target, runtime: runtime)
    }

    func followHCRemoteStatus(panelID: UUID, target: HCRemoteTarget, runtime: HCPanelSession) {
        let bind: (HCLifecycle) -> Void = { [weak self, weak runtime] lifecycle in
            guard let self, let runtime,
                  let binding = HCMachineTarget.statusBinding(lifecycle, target: target) else { return }
            self.observeHCRemoteStatus(panelID: panelID, session: runtime.session, key: binding.0, machineName: binding.1)
        }
        hcRemoteStatusFollowers[panelID] = runtime.$lifecycle.sink { bind($0) }
    }

    /// Called by the hc runtime after resolving an exact remote terminal key.
    /// One inventory subscription drives the same journal/detector paths as
    /// local agents; surface reattachment does not create another subscriber.
    func observeHCRemoteStatus(panelID: UUID, session: any HCSession,
                               key: HCTerminalKey, machineName: String?) {
        guard hcRemoteStatusBindings[panelID]?.key != key else { return }
        hcRemoteStatusBindings[panelID] = HCRemoteStatusBinding(workspace: self, panelID: panelID,
            session: session, key: key, machineName: machineName)
    }

    /// C11H-87: a remote terminal's doorbell owner and status from its core.
    /// A status change while the agent owns the terminal is a reported turn
    /// edge, so mail queued during a turn rings when the agent goes idle. No
    /// remote PID is ever passed to a local process lookup.
    ///
    /// C11H-123: once a Codex's own signal has ended a turn, hc's working or
    /// blocked is a hint: with no hc time, or a time at or before that turn
    /// end, it is not an edge, and the word is not recorded, so a report that
    /// later carries a newer hc time is considered again.
    func noteHCRemoteMailbox(panelID: UUID, ownsTerminal: Bool, status: String?, statusMs: Int64? = nil,
                             reconnecting: Bool = false) {
        guard panels[panelID] != nil else { return }
        let wasOwned = hcRemoteAgentOwnsTerminal[panelID] == true
        // C11H-184: an agent back in front after a reconnect rings mail held
        // meanwhile, even when its status word did not change.
        defer {
            if !wasOwned, ownsTerminal, mailboxStdinState.buffer.pendingCount(surfaceId: panelID) > 0 {
                flushBufferedMailboxStdin(surfaceId: panelID, trigger: .agentPrompt)
            }
        }
        hcRemoteAgentOwnsTerminal[panelID] = ownsTerminal
        if reconnecting {
            if hcRemoteMailboxReconnecting[panelID] == nil {
                let since = Date()
                hcRemoteMailboxReconnecting[panelID] = since
                relookAfterOwnershipWindow(surfaceId: panelID) { $0.hcRemoteMailboxReconnecting[panelID] == since }
            }
        } else {
            hcRemoteMailboxReconnecting.removeValue(forKey: panelID)
        }
        if ownsTerminal, let status { hcRemoteReportedStatus[panelID] = status } else { hcRemoteReportedStatus.removeValue(forKey: panelID) }
        let previous = hcRemoteMailboxStatus[panelID]
        if ownsTerminal, let status, let atPrompt = HCRemoteMailboxForeground.turnEdge(previous: previous, current: status),
           !atPrompt, CodexTurnAuthority.hcWordIsStale(status, hcStampMs: statusMs,
                turnEndMs: CodexTurnAuthority.turnEndMs(mailboxJournalSnapshot(panelID))) {
            return
        }
        if ownsTerminal, let status {
            if previous != status { hcRemoteMailboxStatusSince[panelID] = Date() }
            hcRemoteMailboxStatus[panelID] = status
        } else {
            hcRemoteMailboxStatus.removeValue(forKey: panelID)
            hcRemoteMailboxStatusSince.removeValue(forKey: panelID)
        }
        // C11H-237: hc's `error` alone is no turn edge (C11H-87); once the
        // agent's journal also shows its turn over, the two agree it ended.
        if ownsTerminal, status == "error", previous != "error", remoteTurnEndConfirmed(panelID) {
            let ended = mailboxJournalTurnEndedAt[panelID]
                ?? mailboxJournalSnapshot(panelID).map { Date(timeIntervalSince1970: Double($0.sinceMs) / 1000) } ?? Date()
            noteMailboxAgentLifecycle(surfaceId: panelID, source: .reported, activity: .idle, at: ended, agentPid: nil)
            return
        }
        guard ownsTerminal, let atPrompt = HCRemoteMailboxForeground.turnEdge(previous: previous, current: status) else { return }
        noteMailboxAgentLifecycle(surfaceId: panelID, source: .reported, activity: atPrompt ? .idle : .working, agentPid: nil)
    }

    /// C11H-123: a Return into a Codex on another machine starts its next
    /// turn in the journal (`CodexTurnAuthority.submitStart`), so that turn
    /// reads working and holds mail until the relayed turn end. Only when
    /// Codex's own signal is in charge (it has ended a turn), the journal
    /// shows it idle, and hc still reports the old `working` (with hc's
    /// word at idle, Codex's next `working` dates the turn itself).
    func noteRemoteCodexTurnStart(surfaceId: UUID, at: Date) {
        guard let snapshot = remoteCodexAwaitingNextTurn(surfaceId) else { return }
        appendRemoteCodexJournal(CodexTurnAuthority.submitStart(owner: snapshot.owner, workspaceID: id, at: at))
    }

    /// The journal of a remote Codex whose next Return would start its turn
    /// (`noteRemoteCodexTurnStart`), or nil.
    private func remoteCodexAwaitingNextTurn(_ surfaceId: UUID) -> JournalSnapshot? {
        guard hcRemoteStatusBindings[surfaceId] != nil || (panels[surfaceId] as? TerminalPanel)?.hcRemoteTarget != nil,
              hcRemoteReportedStatus[surfaceId] == "working",
              let snapshot = mailboxJournalSnapshot(surfaceId), !snapshot.isHistorical, snapshot.phase == .idle,
              snapshot.owner.sessionID.hasPrefix("hc-"), CodexTurnAuthority.turnEndMs(snapshot) != nil else { return nil }
        return snapshot
    }

    private func appendRemoteCodexJournal(_ draft: JournalDraft) {
        if let seam = journalAppendForTesting { seam(draft); return }
        DispatchQueue.global(qos: .utility).async { _ = try? JournalCoordinator.shared.append(draft) }
    }

    /// C11H-123: an operator's Return into a remote Codex that the next-turn
    /// rule would start a turn for. The composer is read before the Return
    /// reaches the terminal, as for a socket Return (C11-407), so the check
    /// `MailboxNoOpReturn.settle` later can take back a turn that a Return
    /// on an empty composer started. Only for a panel on another machine, in
    /// that state, with an empty or suggestion composer.
    func noteRemoteCodexReturnKey(surfaceId: UUID, at: Date) {
        guard remoteCodexAwaitingNextTurn(surfaceId) != nil, let read = readMailboxComposer(surfaceId),
              MailboxNoOpReturn.admits(read.state) else { return }
        checkMailboxNoOpReturn(surfaceId: surfaceId, probe: MailboxNoOpReturn.Probe(
            region: read.region, mark: mailboxStdinState.buffer.noOpReturnMark(surfaceId: surfaceId, at: at)))
    }

    /// C11H-87: what the doorbell gate reads for one terminal panel right now
    /// (foreground owner and turn clock). Read-only; for diagnostics and tests.
    func mailboxDoorbellGateState(surfaceId: UUID) -> (ownsTerminal: Bool, promptGate: MailboxStdinBuffer.PromptGate)? {
        guard let terminalPanel = panels[surfaceId] as? TerminalPanel else { return nil }
        let gate = mailboxDeliveryGate(surfaceId: surfaceId, terminalPanel: terminalPanel)
        return (gate.ownsTerminal, mailboxPromptGate(surfaceId: surfaceId, gate: gate))
    }

    func noteHCRemoteForeground(_ foreground: HCForeground?, panelID: UUID) {
        if let foreground {
            hcRemoteForeground[panelID] = foreground
        } else {
            hcRemoteForeground.removeValue(forKey: panelID)
        }
    }

    /// Read the current M7 title-bar state for a surface as a SwiftUI view state.
    func panelTitleBarState(panelId: UUID) -> PanelTitleBarState {
        // Sidebar-hot: called for every agent surface of every workspace on
        // each sidebar body evaluation. Ask for the two keys it reads rather
        // than a whole converted source map.
        let snapshot = PanelMetadataStore.shared.getMetadata(
            workspaceId: id,
            surfaceId: panelId,
            keys: [MetadataKey.title, MetadataKey.description, MetadataKey.mailboxAddress]
        )
        let title = snapshot.metadata[MetadataKey.title] as? String
        let description = snapshot.metadata[MetadataKey.description] as? String
        let mailboxAddress = (snapshot.metadata[MetadataKey.mailboxAddress] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // C11-397: every terminal shows the mailbox cell; another panel kind
        // shows it once it has mail. The summary read also starts tracking.
        let showsMailbox = PanelTitleBarState.showsMailbox(
            panelType: panels[panelId]?.panelType,
            hasMail: MailboxBadgeStore.shared.summary(workspace: self, panelId: panelId).hasMail
        )
        return PanelTitleBarState(
            title: title,
            description: description,
            titleSource: Self.extractSource(snapshot.sources[MetadataKey.title]),
            descriptionSource: Self.extractSource(snapshot.sources[MetadataKey.description]),
            descriptionUpdatedAt: description == nil ? nil : Self.extractTimestamp(snapshot.sources[MetadataKey.description]),
            visible: titleBarVisible,
            collapsed: titleBarCollapsed[panelId] ?? true,
            mailboxAddress: (mailboxAddress?.isEmpty ?? true) ? nil : mailboxAddress,
            showsMailbox: showsMailbox,
            placement: SessionPlacement.shown(
                on: panels[panelId]?.panelType,
                stored: sessionPlacements[panelId]
            ),
            isTerminal: panels[panelId]?.panelType == .terminal
        )
    }

    private static func extractSource(_ entry: [String: Any]?) -> MetadataSource? {
        guard let name = entry?["source"] as? String else { return nil }
        return MetadataSource(rawValue: name)
    }

    /// C11H-278: every panel with a description, in sidebar order, with when
    /// its text last changed. `sidebar.state` reports these beside the cards.
    /// Reads the store directly: the title-bar state would also start mailbox
    /// tracking for every panel an agent's read touches.
    func sidebarDescriptionEntries() -> [(panelId: UUID, description: String, updatedAt: Date?)] {
        let store = PanelMetadataStore.shared
        return sidebarOrderedPanelIds().compactMap { panelId in
            guard let description = store.metadataValue(
                workspaceId: id, surfaceId: panelId, key: MetadataKey.description
            ) as? String, !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return (panelId, description, store.descriptionUpdatedAt(workspaceId: id, surfaceId: panelId))
        }
    }

    /// C11H-278: a source record's `ts` (when the key's text last changed),
    /// through the store's one guard.
    private static func extractTimestamp(_ entry: [String: Any]?) -> Date? {
        PanelMetadataStore.editTime(ts: entry?["ts"] as? Double)
    }

    /// C11H-278: the socket fields for a description's edit time, shared by
    /// `panel.get_titlebar_state`, `system.tree` and `sidebar.state`. The time
    /// is local with its offset (the `created_at` form); the age is whole seconds.
    nonisolated static func descriptionAgeFields(updatedAt: Date?, now: Date = Date()) -> [String: Any] {
        guard let updatedAt else {
            return ["description_updated_at": NSNull(), "description_age_seconds": NSNull()]
        }
        return [
            "description_updated_at": PanelLineageNode.localTimestamp(updatedAt),
            "description_age_seconds": max(0, Int(now.timeIntervalSince(updatedAt))),
        ]
    }

    /// Toggle per-surface collapse. User-initiated toggles mark the surface so
    /// auto-expand no longer applies for the remainder of the session.
    func toggleSurfaceTitleBarCollapsed(panelId: UUID) {
        let current = titleBarCollapsed[panelId] ?? true
        titleBarCollapsed[panelId] = !current
        titleBarUserCollapsed.insert(panelId)
    }

    /// Read the current M7 title-bar state for a surface as a socket-ready dict.
    func titleBarStatePayload(panelId: UUID) -> [String: Any] {
        let snapshot = PanelMetadataStore.shared.getMetadata(workspaceId: id, surfaceId: panelId)
        var payload: [String: Any] = [:]
        payload["surface_id"] = panelId.uuidString
        let descriptionString = snapshot.metadata[MetadataKey.description] as? String
        if let title = snapshot.metadata[MetadataKey.title] as? String {
            payload["title"] = title
            if let info = snapshot.sources[MetadataKey.title] {
                if let src = info["source"] { payload["title_source"] = src }
                if let ts = info["ts"] { payload["title_ts"] = ts }
            }
            payload["sidebar_label"] = TitleFormatting.sidebarLabel(from: title)
        }
        if let description = descriptionString {
            payload["description"] = description
            if let info = snapshot.sources[MetadataKey.description] {
                if let src = info["source"] { payload["description_source"] = src }
                if let ts = info["ts"] { payload["description_ts"] = ts }
            }
        }
        payload.merge(Self.descriptionAgeFields(
            updatedAt: descriptionString == nil ? nil : Self.extractTimestamp(snapshot.sources[MetadataKey.description])
        )) { _, new in new }
        let collapsed = titleBarCollapsed[panelId] ?? true
        payload["collapsed"] = collapsed
        payload["effective_collapsed"] = collapsed || (descriptionString?.isEmpty ?? true)
        payload["visible"] = titleBarVisible
        return payload
    }

    /// Tier 1 Phase 2: re-install persisted metadata from a session snapshot
    /// after `restorePane` rebuilds the panel set. Silent — restore bypasses
    /// the precedence chain (the snapshot IS the prior session's source of
    /// truth). Runs before `pruneSurfaceMetadata` so anything not in the
    /// current panel set gets cleaned up on the same tick.
    /// Persisted-metadata marker written by builds that record launch-stamped
    /// models at the `heuristic` tier. Never enters the live store.
    nonisolated static let modelTieringMarkerKey = "c11.model_tiering"

    /// Snapshots written before launch stamps moved to the `heuristic` tier hold
    /// the launch's model at `declare`, which would outrank a detected model
    /// forever. A snapshot without the tiering marker predates the change, so its
    /// `model`/`model_label` are demoted to the launch-stamp tier. Later snapshots
    /// carry the marker and restore verbatim (an agent's own `set-agent --model`
    /// stays `declare`).
    nonisolated static func migrateLaunchStampTiers(
        values: inout [String: Any],
        sources: inout [String: PanelMetadataStore.SourceRecord]
    ) {
        let migrated = values.removeValue(forKey: modelTieringMarkerKey) != nil
        sources.removeValue(forKey: modelTieringMarkerKey)
        guard !migrated else { return }
        for key in [MetadataKey.model, MetadataKey.modelLabel] {
            if let record = sources[key], record.source == .declare {
                sources[key] = PanelMetadataStore.SourceRecord(source: .heuristic, ts: record.ts)
            }
        }
    }

    private func restoreSurfaceMetadataFromSnapshot(
        panels snapshotPanels: [SessionPanelSnapshot]
    ) {
        for panelSnapshot in snapshotPanels {
            guard let persistedValues = panelSnapshot.metadata else { continue }
            let persistedSources = panelSnapshot.metadataSources ?? [:]
            let panelId = panelSnapshot.id
            guard panels[panelId] != nil else { continue }
            var values = PersistedMetadataBridge.decodeValues(persistedValues)
            var sources = PersistedMetadataBridge.decodeSources(persistedSources)
            // CMUX-10: persistent-flash timers are process-local and never
            // survive a restart. Drop any persisted `flash_state` entry on
            // restore so external agents reading `surface.get_metadata`
            // do not see an attention state with no live timer behind it.
            values.removeValue(forKey: FlashState.metadataKey)
            sources.removeValue(forKey: FlashState.metadataKey)
            Self.migrateLaunchStampTiers(values: &values, sources: &sources)
            // Persisted derived liveness is not evidence from this app instance,
            // whoever owns the panel (C11H-323): a survivor's agent may have
            // ended its turn while c11 was down. Its lifecycle comes from a real
            // read: the journal (its drained hooks, an unresolved ask), hc's
            // status for the terminal (`PanelLivenessDeriver.onHCStatus`), or
            // the agent's next edge. An explicit or OSC value is the agent's own
            // and keeps its precedence.
            if sources[MetadataKey.activity]?.source == .derived {
                values.removeValue(forKey: MetadataKey.activity)
                sources.removeValue(forKey: MetadataKey.activity)
            }
            PanelMetadataStore.shared.restoreFromSnapshot(
                workspaceId: id,
                surfaceId: panelId,
                values: values,
                sources: sources
            )
            PanelAttentionService.shared.syncFromMetadata(
                workspaceId: id,
                surfaceId: panelId
            )
            // During session restore this workspace is not installed in the
            // AppDelegate registry yet, so service-wide lookup cannot project
            // attention back onto `self`. Keep the local render cache aligned
            // with the restored metadata before the workspace is published.
            setAttentionSnapshot(
                PanelMetadataStore.shared.attentionSnapshot(workspaceId: id, surfaceId: panelId),
                forSurface: panelId
            )
            // The snapshot's `customColor` (applied when the panel was created)
            // owns the tab color; re-mirror it over the restored blob, which may
            // predate the `color` key. Then paint the restored `icon`.
            mirrorPanelColorToMetadata(panelId: panelId)
            syncPanelIconFromMetadata(panelId: panelId)
            if let rawActivity = values[MetadataKey.activity] as? String,
               let activity = SidebarActivityState(rawValue: rawActivity) {
                derivedActivityByPanel[panelId] = activity
            } else {
                derivedActivityByPanel.removeValue(forKey: panelId)
            }
            // Metadata is back. Sync an explicit or declare title the way
            // set-title does. Do not write a custom title: resolvedPanelTitle
            // prefers one, and set-title writes metadata only, so a custom
            // title would mask it. launch-agent --title is source declare.
            if panelSnapshot.shouldSyncExplicitOrDeclareMetadataTitle {
                syncPanelTitleFromMetadata(panelId: panelId)
            }
        }
    }

    /// CMUX-11 Phase 3: re-install persisted pane metadata after the layout
    /// is rebuilt. Each leaf entry pairs a freshly minted `PaneID` with the
    /// snapshot that created it; we rehydrate `PaneMetadataStore` under the
    /// new pane UUID, preserving the original `(source, ts)` records so the
    /// precedence chain survives the restart. Silent — same contract as the
    /// surface restore path.
    private func restoreAreaMetadataFromSnapshot(
        leafEntries: [SessionAreaRestoreEntry]
    ) {
        for entry in leafEntries {
            guard let persistedValues = entry.snapshot.metadata,
                  !persistedValues.isEmpty else { continue }
            let persistedSources = entry.snapshot.metadataSources ?? [:]
            // CMUX-11 Phase 3 acceptance: enforce the 64 KiB per-pane cap on
            // restore so a hand-edited or version-skewed snapshot cannot
            // rehydrate an over-cap blob and leave the live store violating
            // its own invariant. Drops largest-encoded keys first; survivors
            // dictate which sidecar entries we install.
            let cappedValues = PersistedMetadataBridge.enforceSizeCap(
                persistedValues,
                entityKind: "pane",
                entityId: entry.paneId.id
            )
            guard !cappedValues.isEmpty else { continue }
            let alignedSources = persistedSources.filter { cappedValues.keys.contains($0.key) }
            let values = PersistedMetadataBridge.decodeValues(cappedValues)
            let sources = PersistedMetadataBridge.decodeSources(alignedSources)
            AreaMetadataStore.shared.restoreFromSnapshot(
                workspaceId: id,
                paneId: entry.paneId.id,
                values: values,
                sources: sources
            )
        }
    }

    /// CMUX-11 Phase 3: drop pane metadata entries for panes no longer in the
    /// live set. Called from production session restore so a snapshot that
    /// loads with fewer panes than the live state (or a partially-failed
    /// restore) doesn't leave orphan rows in the singleton store. The
    /// DEBUG `debugForceMetadataSaveAndLoad` rail bypasses this path; it
    /// drains stale state by clearing per-pane before replay instead.
    func prunePaneMetadata(validPaneIds: Set<UUID>) {
        AreaMetadataStore.shared.pruneWorkspace(
            workspaceId: id,
            validPaneIds: validPaneIds
        )
    }

    func pruneSurfaceMetadata(validSurfaceIds: Set<UUID>) {
        panelDirectories = panelDirectories.filter { validSurfaceIds.contains($0.key) }
        panelTitles = panelTitles.filter { validSurfaceIds.contains($0.key) }
        panelCustomTitles = panelCustomTitles.filter { validSurfaceIds.contains($0.key) }
        panelCustomColors = panelCustomColors.filter { validSurfaceIds.contains($0.key) }
        pinnedPanelIds = pinnedPanelIds.filter { validSurfaceIds.contains($0) }
        manualUnreadPanelIds = manualUnreadPanelIds.filter { validSurfaceIds.contains($0) }
        panelGitBranches = panelGitBranches.filter { validSurfaceIds.contains($0.key) }
        panelGitContexts = panelGitContexts.filter { validSurfaceIds.contains($0.key) }
        manualUnreadMarkedAt = manualUnreadMarkedAt.filter { validSurfaceIds.contains($0.key) }
        panelListeningPorts = panelListeningPorts.filter { validSurfaceIds.contains($0.key) }
        panelTTYNames = panelTTYNames.filter { validSurfaceIds.contains($0.key) }
        hcLocalOwnership.prune(keeping: validSurfaceIds)
        panelShellActivityStates = panelShellActivityStates.filter { validSurfaceIds.contains($0.key) }
        panelShellEdgeAt = panelShellEdgeAt.filter { validSurfaceIds.contains($0.key) }
        panelPromptIdleReportAt = panelPromptIdleReportAt.filter { validSurfaceIds.contains($0.key) }
        panelLiveShellResumePrompt = panelLiveShellResumePrompt.filter { validSurfaceIds.contains($0.key) }
        // TEL-4: drop derived-activity for surfaces that no longer exist so the
        // @Published map doesn't leak stale liveness for pruned surfaces.
        derivedActivityByPanel = derivedActivityByPanel.filter { validSurfaceIds.contains($0.key) }
        attentionByPanel = attentionByPanel.filter { validSurfaceIds.contains($0.key) }
        delegationOwnerTitlesByPanel = delegationOwnerTitlesByPanel.filter { validSurfaceIds.contains($0.key) }
        delegationDepthByPanel = delegationDepthByPanel.filter { validSurfaceIds.contains($0.key) }
        coldAgentSurfaceIds = coldAgentSurfaceIds.filter { validSurfaceIds.contains($0) }
        promptCacheExpiredAgentIds = promptCacheExpiredAgentIds.filter { validSurfaceIds.contains($0) }
        detectedTerminalTypesByPanel = detectedTerminalTypesByPanel.filter {
            validSurfaceIds.contains($0.key)
        }
        forgetRetiredMailboxDoorbells(validSurfaceIds: validSurfaceIds)
        mailboxStdinState.buffer.retainOnly(surfaceIds: validSurfaceIds)
        panelPullRequests = panelPullRequests.filter { validSurfaceIds.contains($0.key) }
        PanelAttentionService.shared.prune(
            workspaceId: id,
            validSurfaceIds: validSurfaceIds
        )
        titleBarCollapsed = titleBarCollapsed.filter { validSurfaceIds.contains($0.key) }
        titleBarUserCollapsed = titleBarUserCollapsed.filter { validSurfaceIds.contains($0) }
        panelSheetStatusEntered = panelSheetStatusEntered.filter { validSurfaceIds.contains($0.key) }
        recomputeListeningPorts()
    }

    /// C11H-238: a port scan reports every panel on every pass; republish the
    /// workspace only when this panel's ports changed.
    func applyScannedListeningPorts(_ ports: [Int], forPanel panelId: UUID) {
        let next = ports.isEmpty ? nil : ports
        guard panelListeningPorts[panelId] != next else { return }
        GraphChurnMeter.note(.portScanWrite)
        panelListeningPorts[panelId] = next
        recomputeListeningPorts()
    }

    func recomputeListeningPorts() {
        let unique = Set(panelListeningPorts.values.flatMap { $0 }).union(remoteForwardedPorts)
        let next = unique.sorted()
        if listeningPorts != next {
            listeningPorts = next
        }
    }

    func sidebarOrderedPanelIds() -> [UUID] {
        let panePanels: [String: [UUID]] = Dictionary(
            uniqueKeysWithValues: bonsplitController.allPaneIds.map { paneId in
                let panelIds = bonsplitController
                    .tabs(inPane: paneId)
                    .compactMap { tabIdFromBonsplitTabId($0.id) }
                return (paneId.id.uuidString, panelIds)
            }
        )

        let fallbackPanelIds = panels.keys.sorted { $0.uuidString < $1.uuidString }
        let tree = bonsplitController.treeSnapshot()
        return SidebarBranchOrdering.orderedPanelIds(
            tree: tree,
            panePanels: panePanels,
            fallbackPanelIds: fallbackPanelIds
        )
    }

    func sidebarGitBranchesInDisplayOrder(orderedPanelIds: [UUID]) -> [SidebarGitBranchState] {
        SidebarBranchOrdering
            .orderedUniqueBranches(
                orderedPanelIds: orderedPanelIds,
                panelBranches: panelGitBranches,
                fallbackBranch: gitBranch
            )
            .map { SidebarGitBranchState(branch: $0.name, isDirty: $0.isDirty) }
    }

    func sidebarGitBranchesInDisplayOrder() -> [SidebarGitBranchState] {
        sidebarGitBranchesInDisplayOrder(orderedPanelIds: sidebarOrderedPanelIds())
    }

    // (C11-106) `sidebarBranchDirectoryEntriesInDisplayOrder` (both
    // overloads) was retired here. AC24 (C11-104) replaced the legacy
    // text branch+directory sidebar row with the worktree+branch chip
    // row; no production caller for these helpers survived. See the
    // dead-code-cleanup commit on this branch for the safety protocol
    // (grep → compile both `c11-logic` and `c11-unit` schemes → audit
    // snapshot-restore + persistence migration paths).

    func sidebarPullRequestsInDisplayOrder(orderedPanelIds: [UUID]) -> [SidebarPullRequestState] {
        let validPanelPullRequests = panelPullRequests.filter { panelId, state in
            guard let pullRequestBranch = normalizedSidebarBranchName(state.branch) else {
                return true
            }
            return normalizedSidebarBranchName(panelGitBranches[panelId]?.branch) == pullRequestBranch
        }
        return SidebarBranchOrdering.orderedUniquePullRequests(
            orderedPanelIds: orderedPanelIds,
            panelPullRequests: validPanelPullRequests,
            fallbackPullRequest: nil
        )
    }

    func sidebarPullRequestsInDisplayOrder() -> [SidebarPullRequestState] {
        sidebarPullRequestsInDisplayOrder(orderedPanelIds: sidebarOrderedPanelIds())
    }

    // MARK: Status heartbeats (C11H-238)

    /// Identical status re-reports, the agent's "still here", arrive on every
    /// tool call. Their time is kept here at once, unpublished, and written into
    /// `statusEntries` (one publish) within this delay, so a burst of heartbeats
    /// republishes the workspace once and the last one is never lost.
    static var statusHeartbeatFlushDelay: TimeInterval = 5
    private var pendingStatusHeartbeats: [String: Date] = [:]
    private var statusHeartbeatFlushScheduled = false

    func noteStatusHeartbeat(key: String, at date: Date = Date()) {
        guard let existing = statusEntries[key], date > existing.timestamp else { return }
        pendingStatusHeartbeats[key] = date
        guard !statusHeartbeatFlushScheduled else { return }
        statusHeartbeatFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.statusHeartbeatFlushDelay) { [weak self] in
            MainActor.assumeIsolated { self?.flushStatusHeartbeats() }
        }
    }

    /// Writes every pending heartbeat time into `statusEntries` in one publish.
    func flushStatusHeartbeats() {
        statusHeartbeatFlushScheduled = false
        guard !pendingStatusHeartbeats.isEmpty else { return }
        let pending = pendingStatusHeartbeats
        pendingStatusHeartbeats.removeAll()
        var next = statusEntries
        var changed = false
        for (key, date) in pending {
            guard let entry = next[key], date > entry.timestamp else { continue }
            next[key] = entry.reported(at: date)
            changed = true
        }
        guard changed else { return }
        GraphChurnMeter.note(.statusWrite)
        statusEntries = next
    }

    /// The entry with its last-reported time, including a pending heartbeat.
    func statusEntryWithReportedTime(_ entry: SidebarStatusEntry) -> SidebarStatusEntry {
        guard let reported = pendingStatusHeartbeats[entry.key], reported > entry.timestamp else { return entry }
        return entry.reported(at: reported)
    }

    func sidebarStatusEntriesInDisplayOrder() -> [SidebarStatusEntry] {
        statusEntries.values.map(statusEntryWithReportedTime).sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
            return lhs.key < rhs.key
        }
    }

    func sidebarMetadataBlocksInDisplayOrder() -> [SidebarMetadataBlock] {
        metadataBlocks.values.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
            return lhs.key < rhs.key
        }
    }

    var isRemoteWorkspace: Bool {
        remoteConfiguration != nil
    }

    var remoteDisplayTarget: String? {
        remoteConfiguration?.displayTarget
    }

    var hasActiveRemoteTerminalSessions: Bool {
        activeRemoteTerminalSessionCount > 0
    }

    func remoteStatusPayload() -> [String: Any] {
        let heartbeatAgeSeconds: Any = {
            guard let last = remoteLastHeartbeatAt else { return NSNull() }
            return max(0, Date().timeIntervalSince(last))
        }()
        let heartbeatTimestamp: Any = {
            guard let last = remoteLastHeartbeatAt else { return NSNull() }
            return Self.remoteHeartbeatDateFormatter.string(from: last)
        }()
        var payload: [String: Any] = [
            "enabled": remoteConfiguration != nil,
            "state": remoteConnectionState.rawValue,
            "connected": remoteConnectionState == .connected,
            "active_terminal_sessions": activeRemoteTerminalSessionCount,
            "daemon": remoteDaemonStatus.payload(),
            "detected_ports": remoteDetectedPorts,
            "forwarded_ports": remoteForwardedPorts,
            "conflicted_ports": remotePortConflicts,
            "detail": remoteConnectionDetail ?? NSNull(),
            "heartbeat": [
                "count": remoteHeartbeatCount,
                "last_seen_at": heartbeatTimestamp,
                "age_seconds": heartbeatAgeSeconds,
            ],
        ]
        if let endpoint = remoteProxyEndpoint {
            var proxy: [String: Any] = [
                "state": "ready",
                "host": endpoint.host,
                "port": endpoint.port,
                "schemes": ["socks5", "http_connect"],
                "url": "socks5://\(endpoint.host):\(endpoint.port)",
            ]
#if DEBUG
            // Tagged Debug builds hand the broker's credential to the tests_v2 ssh scripts over
            // the same-user socket. Release builds never report it.
            if let credential = endpoint.credential {
                proxy["auth"] = ["username": credential.username, "password": credential.password]
            }
#endif
            payload["proxy"] = proxy
        } else {
            let proxyState: String
            if hasProxyOnlyRemoteSidebarError {
                proxyState = "error"
            } else {
                switch remoteConnectionState {
                case .connecting:
                    proxyState = "connecting"
                case .error:
                    proxyState = "error"
                default:
                    proxyState = "unavailable"
                }
            }
            payload["proxy"] = [
                "state": proxyState,
                "host": NSNull(),
                "port": NSNull(),
                "schemes": ["socks5", "http_connect"],
                "url": NSNull(),
                "error_code": proxyState == "error" ? "proxy_unavailable" : NSNull(),
            ]
        }
        if let remoteConfiguration {
            payload["destination"] = remoteConfiguration.destination
            payload["port"] = remoteConfiguration.port ?? NSNull()
            payload["has_identity_file"] = remoteConfiguration.identityFile != nil
            payload["has_ssh_options"] = !remoteConfiguration.sshOptions.isEmpty
            payload["local_proxy_port"] = remoteConfiguration.localProxyPort ?? NSNull()
        } else {
            payload["destination"] = NSNull()
            payload["port"] = NSNull()
            payload["has_identity_file"] = false
            payload["has_ssh_options"] = false
            payload["local_proxy_port"] = NSNull()
        }
        return payload
    }

    /// C11-237: a workspace that turns remote must not keep the git identity
    /// the local probe already derived for its panels. A pending probe is
    /// dropped at apply time (it re-checks `isRemoteWorkspace`); this clears
    /// what a finished probe left, immediately, without waiting for a cwd change.
    private func clearLocalGitIdentity() {
        for panelId in panels.keys {
            if panelGitBranches[panelId] != nil { clearPanelGitBranch(panelId: panelId) }
            if panelPullRequests[panelId] != nil { clearPanelPullRequest(panelId: panelId) }
            updatePanelGitContext(panelId: panelId, context: nil)
            for key in [MetadataKey.worktree, MetadataKey.branch] {
                PanelMetadataStore.shared.setInternal(
                    workspaceId: id,
                    surfaceId: panelId,
                    key: key,
                    value: "",
                    source: .derived
                )
            }
        }
    }

    func configureRemoteConnection(_ configuration: WorkspaceRemoteConfiguration, autoConnect: Bool = true) {
        remoteConfiguration = configuration
        clearLocalGitIdentity()
        seedInitialRemoteTerminalSessionIfNeeded(configuration: configuration)
        remoteDetectedPorts = []
        remoteForwardedPorts = []
        remotePortConflicts = []
        remoteProxyEndpoint = nil
        remoteHeartbeatCount = 0
        remoteLastHeartbeatAt = nil
        remoteConnectionDetail = nil
        remoteDaemonStatus = WorkspaceRemoteDaemonStatus()
        statusEntries.removeValue(forKey: Self.remoteErrorStatusKey)
        statusEntries.removeValue(forKey: Self.remotePortConflictStatusKey)
        remoteLastErrorFingerprint = nil
        remoteLastDaemonErrorFingerprint = nil
        remoteLastPortConflictFingerprint = nil
        recomputeListeningPorts()

        let previousController = remoteSessionController
        activeRemoteSessionControllerID = nil
        remoteSessionController = nil
        previousController?.stop()
        applyRemoteProxyEndpointUpdate(nil)
        applyBrowserRemoteWorkspaceStatusToPanels()

        guard autoConnect else {
            remoteConnectionState = .disconnected
            applyBrowserRemoteWorkspaceStatusToPanels()
            return
        }

        remoteConnectionState = .connecting
        applyBrowserRemoteWorkspaceStatusToPanels()
        let controllerID = UUID()
        let controller = WorkspaceRemoteSessionController(
            workspace: self,
            configuration: configuration,
            controllerID: controllerID
        )
        activeRemoteSessionControllerID = controllerID
        remoteSessionController = controller
        controller.start()
    }

    func reconnectRemoteConnection() {
        guard let configuration = remoteConfiguration else { return }
        configureRemoteConnection(configuration, autoConnect: true)
    }

    func disconnectRemoteConnection(clearConfiguration: Bool = false) {
        let previousController = remoteSessionController
        activeRemoteSessionControllerID = nil
        remoteSessionController = nil
        previousController?.stop()
        activeRemoteTerminalSurfaceIds.removeAll()
        activeRemoteTerminalSessionCount = 0
        remoteDetectedPorts = []
        remoteForwardedPorts = []
        remotePortConflicts = []
        remoteProxyEndpoint = nil
        remoteHeartbeatCount = 0
        remoteLastHeartbeatAt = nil
        remoteConnectionState = .disconnected
        remoteConnectionDetail = nil
        remoteDaemonStatus = WorkspaceRemoteDaemonStatus()
        statusEntries.removeValue(forKey: Self.remoteErrorStatusKey)
        statusEntries.removeValue(forKey: Self.remotePortConflictStatusKey)
        remoteLastErrorFingerprint = nil
        remoteLastDaemonErrorFingerprint = nil
        remoteLastPortConflictFingerprint = nil
        if clearConfiguration {
            remoteConfiguration = nil
        }
        applyRemoteProxyEndpointUpdate(nil)
        applyBrowserRemoteWorkspaceStatusToPanels()
        recomputeListeningPorts()
    }

    private func clearRemoteConfigurationIfWorkspaceBecameLocal() {
        guard panels.isEmpty, remoteConfiguration != nil else { return }
        disconnectRemoteConnection(clearConfiguration: true)
    }

    private func seedInitialRemoteTerminalSessionIfNeeded(configuration: WorkspaceRemoteConfiguration) {
        guard configuration.terminalStartupCommand?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return
        }
        guard activeRemoteTerminalSurfaceIds.isEmpty else { return }
        let terminalIds = panels.compactMap { panelId, panel in
            panel is TerminalPanel ? panelId : nil
        }
        guard terminalIds.count == 1, let initialPanelId = terminalIds.first else { return }
        trackRemoteTerminalSurface(initialPanelId)
    }

    private func trackRemoteTerminalSurface(_ panelId: UUID) {
        // C11-727: the mark travels with the terminal and never clears.
        (panels[panelId] as? TerminalPanel)?.surface.hasRunOnAnotherMachine = true
        guard activeRemoteTerminalSurfaceIds.insert(panelId).inserted else { return }
        activeRemoteTerminalSessionCount = activeRemoteTerminalSurfaceIds.count
    }

    private func untrackRemoteTerminalSurface(_ panelId: UUID) {
        guard activeRemoteTerminalSurfaceIds.remove(panelId) != nil else { return }
        activeRemoteTerminalSessionCount = activeRemoteTerminalSurfaceIds.count
        maybeDemoteRemoteWorkspaceAfterSSHSessionEnded()
    }

    private func maybeDemoteRemoteWorkspaceAfterSSHSessionEnded() {
        guard activeRemoteTerminalSurfaceIds.isEmpty, remoteConfiguration != nil else { return }
        let hasBrowserPanels = panels.values.contains { $0 is BrowserPanel }
        if !hasBrowserPanels {
            if remoteConnectionState == .error || remoteDaemonStatus.state == .error || remoteConnectionState == .connecting {
                return
            }
            disconnectRemoteConnection(clearConfiguration: true)
        }
    }

    func markRemoteTerminalSessionEnded(surfaceId: UUID, relayPort: Int?) {
        guard let relayPort,
              relayPort > 0,
              remoteConfiguration?.relayPort == relayPort else {
            return
        }
        untrackRemoteTerminalSurface(surfaceId)
    }

    func teardownRemoteConnection() {
        disconnectRemoteConnection(clearConfiguration: true)
    }

    func applyRemoteConnectionStateUpdate(
        _ state: WorkspaceRemoteConnectionState,
        detail: String?,
        target: String
    ) {
        let trimmedDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let proxyOnlyError = trimmedDetail.map(Self.isProxyOnlyRemoteError) ?? false
        let preserveConnectedStateForRetry =
            state == .connecting && preservesSSHTerminalConnection && hasProxyOnlyRemoteSidebarError
        let effectiveState: WorkspaceRemoteConnectionState
        if state == .error && proxyOnlyError && preservesSSHTerminalConnection {
            effectiveState = .connected
        } else if preserveConnectedStateForRetry {
            effectiveState = .connected
        } else {
            effectiveState = state
        }

        remoteConnectionState = effectiveState
        remoteConnectionDetail = detail
        applyBrowserRemoteWorkspaceStatusToPanels()

        if let trimmedDetail, !trimmedDetail.isEmpty, (state == .error || proxyOnlyError) {
            let statusPrefix = proxyOnlyError ? "Remote proxy unavailable" : "SSH error"
            let statusIcon = proxyOnlyError ? "exclamationmark.triangle.fill" : "network.slash"
            let notificationTitle = proxyOnlyError ? "Remote Proxy Unavailable" : "Remote SSH Error"
            let logSource = proxyOnlyError ? "remote-proxy" : "remote"
            statusEntries[Self.remoteErrorStatusKey] = SidebarStatusEntry(
                key: Self.remoteErrorStatusKey,
                value: "\(statusPrefix) (\(target)): \(trimmedDetail)",
                icon: statusIcon,
                color: nil,
                timestamp: Date()
            )

            let fingerprint = "connection:\(trimmedDetail)"
            if remoteLastErrorFingerprint != fingerprint {
                remoteLastErrorFingerprint = fingerprint
                appendSidebarLog(
                    message: "\(statusPrefix) (\(target)): \(trimmedDetail)",
                    level: .error,
                    source: logSource
                )
                AppDelegate.shared?.notificationStore?.addNotification(
                    workspaceId: id,
                    surfaceId: nil,
                    title: notificationTitle,
                    subtitle: target,
                    body: trimmedDetail
                )
            }
            return
        }

        if !preserveConnectedStateForRetry && state != .error {
            statusEntries.removeValue(forKey: Self.remoteErrorStatusKey)
            remoteLastErrorFingerprint = nil
        }
    }

    fileprivate func applyRemoteDaemonStatusUpdate(_ status: WorkspaceRemoteDaemonStatus, target: String) {
        remoteDaemonStatus = status
        applyBrowserRemoteWorkspaceStatusToPanels()
        guard status.state == .error else {
            remoteLastDaemonErrorFingerprint = nil
            return
        }
        let trimmedDetail = status.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "remote daemon error"
        let fingerprint = "daemon:\(trimmedDetail)"
        guard remoteLastDaemonErrorFingerprint != fingerprint else { return }
        remoteLastDaemonErrorFingerprint = fingerprint
        appendSidebarLog(
            message: "Remote daemon error (\(target)): \(trimmedDetail)",
            level: .error,
            source: "remote-daemon"
        )
    }

    fileprivate func applyRemoteProxyEndpointUpdate(_ endpoint: BrowserProxyEndpoint?) {
        remoteProxyEndpoint = endpoint
        for panel in panels.values {
            guard let browserPanel = panel as? BrowserPanel else { continue }
            browserPanel.setRemoteProxyEndpoint(endpoint)
        }
        applyBrowserRemoteWorkspaceStatusToPanels()
    }

    fileprivate func applyRemoteHeartbeatUpdate(count: Int, lastSeenAt: Date?) {
        remoteHeartbeatCount = max(0, count)
        remoteLastHeartbeatAt = lastSeenAt
        applyBrowserRemoteWorkspaceStatusToPanels()
    }

    fileprivate func applyRemotePortsSnapshot(detected: [Int], forwarded: [Int], conflicts: [Int], target: String) {
        remoteDetectedPorts = detected
        remoteForwardedPorts = forwarded
        remotePortConflicts = conflicts
        recomputeListeningPorts()

        if conflicts.isEmpty {
            statusEntries.removeValue(forKey: Self.remotePortConflictStatusKey)
            remoteLastPortConflictFingerprint = nil
            return
        }

        let conflictsList = conflicts.map { ":\($0)" }.joined(separator: ", ")
        statusEntries[Self.remotePortConflictStatusKey] = SidebarStatusEntry(
            key: Self.remotePortConflictStatusKey,
            value: "SSH port conflicts (\(target)): \(conflictsList)",
            icon: "exclamationmark.triangle.fill",
            color: nil,
            timestamp: Date()
        )

        let fingerprint = conflicts.map(String.init).joined(separator: ",")
        guard remoteLastPortConflictFingerprint != fingerprint else { return }
        remoteLastPortConflictFingerprint = fingerprint
        appendSidebarLog(
            message: "Port conflicts while forwarding \(target): \(conflictsList)",
            level: .warning,
            source: "remote-forward"
        )
    }

    func appendSidebarLog(message: String, level: SidebarLogLevel, source: String?) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        logEntries.append(SidebarLogEntry(message: trimmed, level: level, source: source, timestamp: Date()))
        let configuredLimit = UserDefaults.standard.object(forKey: "sidebarMaxLogEntries") as? Int ?? 50
        let limit = max(1, min(500, configuredLimit))
        if logEntries.count > limit {
            logEntries.removeFirst(logEntries.count - limit)
        }
    }

    // MARK: - Panel Operations

    private func seedTerminalInheritanceFontPoints(
        panelId: UUID,
        configTemplate: ghostty_surface_config_s?
    ) {
        guard let fontPoints = configTemplate?.font_size, fontPoints > 0 else { return }
        terminalInheritanceFontPointsByPanelId[panelId] = fontPoints
        lastTerminalConfigInheritanceFontPoints = fontPoints
    }

    private func resolvedTerminalInheritanceFontPoints(
        for terminalPanel: TerminalPanel,
        sourceSurface: ghostty_surface_t,
        inheritedConfig: ghostty_surface_config_s
    ) -> Float? {
        let runtimePoints = c11CurrentSurfaceFontSizePoints(sourceSurface)
        if let rooted = terminalInheritanceFontPointsByPanelId[terminalPanel.id], rooted > 0 {
            if let runtimePoints, abs(runtimePoints - rooted) > 0.05 {
                // Runtime zoom changed after lineage was seeded (manual zoom on descendant);
                // treat runtime as the new root for future descendants.
                return runtimePoints
            }
            return rooted
        }
        if inheritedConfig.font_size > 0 {
            return inheritedConfig.font_size
        }
        return runtimePoints
    }

    private func rememberTerminalConfigInheritanceSource(_ terminalPanel: TerminalPanel) {
        lastTerminalConfigInheritancePanelId = terminalPanel.id
        if let sourceSurface = terminalPanel.surface.surface,
           let runtimePoints = c11CurrentSurfaceFontSizePoints(sourceSurface) {
            let existing = terminalInheritanceFontPointsByPanelId[terminalPanel.id]
            if existing == nil || abs((existing ?? runtimePoints) - runtimePoints) > 0.05 {
                terminalInheritanceFontPointsByPanelId[terminalPanel.id] = runtimePoints
            }
            lastTerminalConfigInheritanceFontPoints =
                terminalInheritanceFontPointsByPanelId[terminalPanel.id] ?? runtimePoints
        }
    }

    func lastRememberedTerminalPanelForConfigInheritance() -> TerminalPanel? {
        guard let panelId = lastTerminalConfigInheritancePanelId else { return nil }
        return terminalPanel(for: panelId)
    }

    func lastRememberedTerminalFontPointsForConfigInheritance() -> Float? {
        lastTerminalConfigInheritanceFontPoints
    }

    /// Candidate terminal panels used as the source when creating inherited Ghostty config.
    /// Preference order:
    /// 1) explicitly preferred terminal panel (when the caller has one),
    /// 2) selected terminal in the target pane,
    /// 3) currently focused terminal in the workspace,
    /// 4) last remembered terminal source,
    /// 5) first terminal tab in the target pane,
    /// 6) deterministic workspace fallback.
    private func terminalPanelConfigInheritanceCandidates(
        preferredPanelId: UUID? = nil,
        inPane preferredPaneId: PaneID? = nil
    ) -> [TerminalPanel] {
        var candidates: [TerminalPanel] = []
        var seen: Set<UUID> = []

        func appendCandidate(_ panel: TerminalPanel?) {
            guard let panel, seen.insert(panel.id).inserted else { return }
            candidates.append(panel)
        }

        if let preferredPanelId,
           let terminalPanel = terminalPanel(for: preferredPanelId) {
            appendCandidate(terminalPanel)
        }

        if let preferredPaneId,
           let selectedSurfaceId = bonsplitController.selectedTab(inPane: preferredPaneId)?.id,
           let selectedPanelId = tabIdFromBonsplitTabId(selectedSurfaceId),
           let selectedTerminalPanel = terminalPanel(for: selectedPanelId) {
            appendCandidate(selectedTerminalPanel)
        }

        if let focusedTerminalPanel {
            appendCandidate(focusedTerminalPanel)
        }

        if let rememberedTerminalPanel = lastRememberedTerminalPanelForConfigInheritance() {
            appendCandidate(rememberedTerminalPanel)
        }

        if let preferredPaneId {
            for bonsplitTab in bonsplitController.tabs(inPane: preferredPaneId) {
                guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id),
                      let terminalPanel = terminalPanel(for: panelId) else { continue }
                appendCandidate(terminalPanel)
            }
        }

        for terminalPanel in panels.values
            .compactMap({ $0 as? TerminalPanel })
            .sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            appendCandidate(terminalPanel)
        }

        return candidates
    }

    /// Picks the first terminal panel candidate used as the inheritance source.
    func terminalPanelForConfigInheritance(
        preferredPanelId: UUID? = nil,
        inPane preferredPaneId: PaneID? = nil
    ) -> TerminalPanel? {
        terminalPanelConfigInheritanceCandidates(
            preferredPanelId: preferredPanelId,
            inPane: preferredPaneId
        ).first
    }

    private func inheritedTerminalConfig(
        preferredPanelId: UUID? = nil,
        inPane preferredPaneId: PaneID? = nil
    ) -> ghostty_surface_config_s? {
        // Walk candidates in priority order and use the first panel with a live surface.
        // This avoids returning nil when the top candidate exists but is not attached yet.
        for terminalPanel in terminalPanelConfigInheritanceCandidates(
            preferredPanelId: preferredPanelId,
            inPane: preferredPaneId
        ) {
            guard let sourceSurface = terminalPanel.surface.surface else { continue }
            var config = cmuxInheritedSurfaceConfig(
                sourceSurface: sourceSurface,
                context: GHOSTTY_SURFACE_CONTEXT_SPLIT
            )
            if let rootedFontPoints = resolvedTerminalInheritanceFontPoints(
                for: terminalPanel,
                sourceSurface: sourceSurface,
                inheritedConfig: config
            ), rootedFontPoints > 0 {
                config.font_size = rootedFontPoints
                terminalInheritanceFontPointsByPanelId[terminalPanel.id] = rootedFontPoints
            }
            rememberTerminalConfigInheritanceSource(terminalPanel)
            if config.font_size > 0 {
                lastTerminalConfigInheritanceFontPoints = config.font_size
            }
            return config
        }

        if let fallbackFontPoints = lastTerminalConfigInheritanceFontPoints {
            var config = ghostty_surface_config_new()
            config.font_size = fallbackFontPoints
#if DEBUG
            dlog(
                "zoom.inherit fallback=lastKnownFont context=split font=\(String(format: "%.2f", fallbackFontPoints))"
            )
#endif
            return config
        }

        return nil
    }

    // MARK: - Size-aware split policy

    /// The result of evaluating a split request against the active size policy.
    struct SplitSizeEvaluation {
        let decision: AreaSizePolicy.Decision
        /// The pane that would be split — the fallback target when the decision is `addTab`.
        let targetPaneId: PaneID
        let sourceKind: String?
        let kindLabel: String
    }

    /// Read a surface's declared `terminal_type` (canonical metadata key), if any.
    func surfaceTerminalKind(panelId: UUID) -> String? {
        PanelMetadataStore.shared.metadataValue(
            workspaceId: id,
            surfaceId: panelId,
            key: MetadataKey.terminalType
        ) as? String
    }

    /// Terminal kind used only for live agent-state presentation.
    ///
    /// A detected shell means the prior agent process exited, so the surface
    /// is now an ordinary terminal even though its durable resume identity is
    /// retained. A recognized agent classification wins. Unknown child
    /// commands fall back to the durable declaration to avoid roster flicker.
    func surfaceActivityTerminalKind(panelId: UUID) -> String? {
        PanelActivityTerminalKindResolver.resolve(
            detectedTerminalType: detectedTerminalTypesByPanel[panelId],
            declaredTerminalType: surfaceTerminalKind(panelId: panelId)
        )
    }

    /// Optional per-surface minimum override (`min_cols` / `min_rows` metadata) —
    /// lets a status strip or log tail declare itself usable smaller than its kind default.
    private func surfaceMinCellsOverride(panelId: UUID) -> (cols: Int?, rows: Int?) {
        let md = PanelMetadataStore.shared.getMetadata(workspaceId: id, surfaceId: panelId).metadata
        func intVal(_ key: String) -> Int? {
            if let i = md[key] as? Int { return i }
            if let n = md[key] as? NSNumber { return n.intValue }
            if let s = md[key] as? String { return Int(s) }
            return nil
        }
        return (intVal("min_cols"), intVal("min_rows"))
    }

    /// The source pane's current font cell size **in points**, falling back to a
    /// default when the surface has not reported metrics yet or is not a terminal.
    ///
    /// Ghostty reports the cell size in backing pixels, while pane frames from
    /// `layoutSnapshot()` are in AppKit points, so divide by the backing scale
    /// factor to keep the two in the same unit before deriving columns × rows.
    private func sourceCellSize(panelId: UUID) -> CGSize {
        guard let host = terminalPanel(for: panelId)?.hostedView else {
            return AreaSizePolicy.fallbackCellSize
        }
        let cs = host.cellSize
        guard cs.width > 0, cs.height > 0 else { return AreaSizePolicy.fallbackCellSize }
        let scale = host.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2.0
        let s = scale > 0 ? scale : 2.0
        return CGSize(width: cs.width / s, height: cs.height / s)
    }

    /// Evaluate a split request against the active size policy. Returns nil when the
    /// pane's geometry is not yet known (no layout) — callers should then proceed
    /// without size enforcement rather than block.
    func evaluateSplitSize(
        sourcePanelId: UUID,
        requested: SplitAxis,
        newIsTerminal: Bool,
        force: Bool
    ) -> SplitSizeEvaluation? {
        guard let paneId = paneIdForPanel(sourcePanelId) else { return nil }
        let snapshot = bonsplitController.layoutSnapshot()
        guard let geom = snapshot.panes.first(where: { $0.paneId == paneId.id.uuidString }) else {
            return nil
        }
        let frame = CGSize(width: geom.frame.width, height: geom.frame.height)
        guard frame.width > 0, frame.height > 0 else { return nil }

        let kind = surfaceTerminalKind(panelId: sourcePanelId)
        let cell = sourceCellSize(panelId: sourcePanelId)

        // Existing child keeps the source kind (with optional metadata override).
        let baseMin = AreaSizePolicy.minCells(forKind: kind)
        let (ovCols, ovRows) = surfaceMinCellsOverride(panelId: sourcePanelId)
        let minCells = AreaCellSize(cols: ovCols ?? baseMin.cols, rows: ovRows ?? baseMin.rows)
        let minExistingPts = AreaSizePolicy.points(minCells, cellSize: cell)

        // New child: a terminal split inherits the source kind (the orchestrator
        // fan-out case — every spawned agent pane must stay usable); a browser /
        // markdown pane uses the point floor.
        let minNewPts: CGSize
        if newIsTerminal {
            minNewPts = minExistingPts
        } else {
            minNewPts = CGSize(
                width: max(minExistingPts.width, AreaSizePolicy.nonTerminalMinPoints.width),
                height: max(minExistingPts.height, AreaSizePolicy.nonTerminalMinPoints.height)
            )
        }
        let minPts = CGSize(
            width: max(minExistingPts.width, minNewPts.width),
            height: max(minExistingPts.height, minNewPts.height)
        )

        let decision = AreaSizePolicy.decide(
            paneFrame: frame,
            requested: requested,
            minPoints: minPts,
            mode: AreaSizeSettings.effectiveMode(),
            force: force
        )
        return SplitSizeEvaluation(
            decision: decision,
            targetPaneId: paneId,
            sourceKind: kind,
            kindLabel: AreaSizePolicy.kindLabel(forKind: kind)
        )
    }

    /// Create a new split with a terminal panel.
    ///
    /// If `workingDirectory` is provided and non-empty, it wins over the
    /// workspace root and the source panel's cwd (see
    /// `newSurfaceWorkingDirectory`). `WorkspaceLayoutExecutor` uses it to honor
    /// explicit `SurfaceSpec.workingDirectory` values in a `WorkspaceApplyPlan`.
    @discardableResult
    func newTerminalSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        focus: Bool = true,
        workingDirectory: String? = nil,
        initialInput: String? = nil,
        startupEnvironment: [String: String] = [:],
        machine: HCMachineRequest = .local
    ) -> TerminalPanel? {
        lastHCRemoteRefusal = nil
        guard let paneId = paneIdForPanel(panelId) else { return nil }
        let inheritedConfig = inheritedTerminalConfig(preferredPanelId: panelId, inPane: paneId)
        // Ticket 12: a split of a terminal on another machine runs there, in
        // that terminal's current remote folder. Its cwd is never resolved here.
        let remoteTarget = HCMachineTarget.placement(request: machine, explicitCwd: workingDirectory,
            source: (panels[panelId] as? TerminalPanel)?.surface.hcRemoteSource)
        lastHCRemoteRefusal = Self.hcRemoteRefusal(machine, target: remoteTarget, unusable: MachinePicker.liveUnusable())
        if lastHCRemoteRefusal != nil { return nil }
        let remoteTerminalStartupCommand = remoteTarget == nil ? remoteTerminalStartupCommand() : nil

        // One cwd rule for every new surface (C11-238): caller override, then
        // the workspace root, then the source panel's cwd, then home.
        let cwdResolution = newSurfaceWorkingDirectory(explicit: workingDirectory, sourcePanelId: panelId)
        let splitWorkingDirectory: String? = remoteTarget == nil ? cwdResolution.path : nil
#if DEBUG
        dlog(
            "split.cwd panelId=\(panelId.uuidString.prefix(5)) source=\(cwdResolution.source?.rawValue ?? "home") root=\(rootDirectory ?? "nil") resolved=\(splitWorkingDirectory ?? "remote")"
        )
#endif

        // Create the new terminal panel.
        let newPanel = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
            configTemplate: inheritedConfig,
            workingDirectory: splitWorkingDirectory,
            initialCommand: remoteTerminalStartupCommand,
            initialInput: initialInput,
            additionalEnvironment: startupEnvironment,
            remoteTarget: remoteTarget
        )
        panels[newPanel.id] = newPanel
        panelTitles[newPanel.id] = newPanel.displayTitle
        followHCRemoteStatus(newPanel)
        if remoteTerminalStartupCommand != nil {
            trackRemoteTerminalSurface(newPanel.id)
        }
        seedTerminalInheritanceFontPoints(panelId: newPanel.id, configTemplate: inheritedConfig)

        // Pre-generate the bonsplit tab ID so we can install the panel mapping before bonsplit
        // mutates layout state (avoids transient "Empty Panel" flashes during split).
        let newBonsplitTab = Bonsplit.Tab(
            title: newPanel.displayTitle,
            icon: newPanel.displayIcon,
            kind: PanelKind.terminal,
            isDirty: newPanel.isDirty,
            isPinned: false,
            displayOrdinal: TerminalController.shared.surfaceOrdinal(forSurfaceUUID: newPanel.id)
        )
        bonsplitTabIdToTabId[newBonsplitTab.id] = newPanel.id
        let previousFocusedPanelId = focusedPanelId

        // Capture the source terminal's hosted view before bonsplit mutates focusedPaneId,
        // so we can hand it to focusPanel as the "move focus FROM" view.
        let previousHostedView = focusedTerminalPanel?.hostedView

        // Create the split with the new tab already present in the new pane.
        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard bonsplitController.splitPane(paneId, orientation: orientation, withTab: newBonsplitTab, insertFirst: insertFirst) != nil else {
            panels.removeValue(forKey: newPanel.id)
            panelTitles.removeValue(forKey: newPanel.id)
            bonsplitTabIdToTabId.removeValue(forKey: newBonsplitTab.id)
            if remoteTerminalStartupCommand != nil {
                untrackRemoteTerminalSurface(newPanel.id)
            }
            terminalInheritanceFontPointsByPanelId.removeValue(forKey: newPanel.id)
            return nil
        }

#if DEBUG
        dlog("split.created pane=\(paneId.id.uuidString.prefix(5)) orientation=\(orientation)")
#endif

        // Suppress the old view's becomeFirstResponder side-effects during SwiftUI reparenting.
        // Without this, reparenting triggers onFocus + ghostty_surface_set_focus on the old view,
        // stealing focus from the new panel and creating model/surface divergence.
        if focus {
            previousHostedView?.suppressReparentFocus()
            focusPanel(newPanel.id, previousHostedView: previousHostedView)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                previousHostedView?.clearSuppressReparentFocus()
            }
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: newPanel.id,
                previousHostedView: previousHostedView
            )
        }

        startRemoteTerminalNowIfNeeded(newPanel, restoring: false)
        return newPanel
    }

    /// C11H-116: a launch still pending in this workspace with the same key (workspace, machine, agent type, model,
    /// effort, task, prompt). A retry of an unanswered `launch-agent` finds it instead of making a second agent.
    func pendingLaunchPanel(forKey key: String) -> TerminalPanel? {
        panels.values.compactMap { $0 as? TerminalPanel }.first { $0.isLaunchPending && $0.launchKey == key }
    }

    /// C11H-96: after a session restore, every remote terminal of this workspace asks for its
    /// headless start, so a hidden workspace's remote panels attach without being shown.
    func startRestoredRemoteTerminalsInBackground() {
        for panel in panels.values.compactMap({ $0 as? TerminalPanel }) {
            let action = HCInputReadyQueue.afterRestoreStart(isRemote: panel.hcRemoteTarget != nil,
                                                             hasNativeSurface: panel.surface.surface != nil)
            if action == .requestBackground { panel.surface.requestBackgroundSurfaceStartIfNeeded() }
        }
    }

    /// C11H-96: a terminal created on another machine starts its hc terminal now,
    /// headless, instead of waiting for a view an agent cannot show.
    private func startRemoteTerminalNowIfNeeded(_ panel: TerminalPanel, restoring: Bool) {
        // C11H-112: every persistent hc terminal, local or remote, starts without waiting for a surface.
        panel.surface.requestHCHeadlessStart(restoring: restoring)
        let action = HCInputReadyQueue.createStart(isRemote: panel.hcRemoteTarget != nil, restoring: restoring,
                                                   hasNativeSurface: panel.surface.surface != nil)
        guard action == .requestBackground else { return }
        panel.surface.requestBackgroundSurfaceStartIfNeeded()
    }

    /// Create a new surface (nested tab) in the specified pane with a terminal panel.
    /// - Parameter focus: nil = focus only if the target pane is already focused (default UI behavior),
    ///                    true = force focus/selection of the new surface,
    ///                    false = never focus (used for internal placeholder repair paths).
    @discardableResult
    func newTerminalSurface(
        inPane paneId: PaneID,
        focus: Bool? = nil,
        workingDirectory: String? = nil,
        initialInput: String? = nil,
        startupEnvironment: [String: String] = [:],
        panelId: UUID? = nil,
        createdAt: Date? = Date(),
        machine: HCMachineRequest = .local
    ) -> TerminalPanel? {
        lastHCRemoteRefusal = nil
        guard !isRetiredForWindowClose else { return nil }

        let shouldFocusNewPanel = focus ?? (bonsplitController.focusedPaneId == paneId)
        let previousFocusedPanelId = focusedPanelId
        let previousHostedView = focusedTerminalPanel?.hostedView

        // The pane's own terminal is the tier-3 source, matching the config
        // inheritance source. Resolve before `inheritedTerminalConfig`, which
        // records the inheritance source as a side effect.
        let cwdSourcePanel = terminalPanelForConfigInheritance(inPane: paneId)
        let cwdSourcePanelId = cwdSourcePanel?.id
        // Ticket 12: placement on another machine; its cwd is a remote path.
        let remoteTarget = HCMachineTarget.placement(request: machine, explicitCwd: workingDirectory,
            source: cwdSourcePanel?.surface.hcRemoteSource)
        lastHCRemoteRefusal = Self.hcRemoteRefusal(machine, target: remoteTarget, unusable: MachinePicker.liveUnusable())
        if lastHCRemoteRefusal != nil { return nil }
        let resolvedWorkingDirectory: String? = remoteTarget == nil ? newSurfaceWorkingDirectory(
            explicit: workingDirectory,
            sourcePanelId: cwdSourcePanelId
        ).path : nil
        let inheritedConfig = inheritedTerminalConfig(inPane: paneId)
        let remoteTerminalStartupCommand = remoteTarget == nil ? remoteTerminalStartupCommand() : nil
        // Pathfinder (2026-11-03): a new terminal on another machine with no
        // folder named there (no --cwd, no same-machine source) starts in the
        // workspace root's home-relative path on that machine, else its home.
        var startupEnvironment = startupEnvironment
        if let remoteTarget, remoteTarget.cwd == nil, panelId == nil,
           let hint = HCMachineTarget.startDirectoryHint(
               localRoot: Self.usableRootDirectory(rootDirectory),
               localHome: FileManager.default.homeDirectoryForCurrentUser.path) {
            startupEnvironment[HCMachineTarget.startDirectoryVariable] = hint
        }

        // Create new terminal panel
        let newPanel = TerminalPanel(
            id: panelId,
            createdAt: createdAt,
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
            configTemplate: inheritedConfig,
            workingDirectory: resolvedWorkingDirectory,
            initialCommand: remoteTerminalStartupCommand,
            initialInput: initialInput,
            additionalEnvironment: startupEnvironment,
            remoteTarget: remoteTarget
        )
        panels[newPanel.id] = newPanel
        panelTitles[newPanel.id] = newPanel.displayTitle
        followHCRemoteStatus(newPanel)
        if remoteTerminalStartupCommand != nil {
            trackRemoteTerminalSurface(newPanel.id)
        }
        seedTerminalInheritanceFontPoints(panelId: newPanel.id, configTemplate: inheritedConfig)

        // Create tab in bonsplit
        guard let newBonsplitTabId = bonsplitController.createTab(
            title: TitleFormatting.sidebarLabel(from: newPanel.displayTitle),
            icon: newPanel.displayIcon,
            kind: PanelKind.terminal,
            isDirty: newPanel.isDirty,
            isPinned: false,
            displayOrdinal: TerminalController.shared.surfaceOrdinal(forSurfaceUUID: newPanel.id),
            inPane: paneId
        ) else {
            panels.removeValue(forKey: newPanel.id)
            panelTitles.removeValue(forKey: newPanel.id)
            if remoteTerminalStartupCommand != nil {
                untrackRemoteTerminalSurface(newPanel.id)
            }
            terminalInheritanceFontPointsByPanelId.removeValue(forKey: newPanel.id)
            return nil
        }

        bonsplitTabIdToTabId[newBonsplitTabId] = newPanel.id

        // bonsplit's createTab may not reliably emit didSelectTab, and its internal selection
        // updates can be deferred. Force a deterministic selection + focus path so the new
        // surface becomes interactive immediately (no "frozen until pane switch" state).
        if shouldFocusNewPanel {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(newBonsplitTabId)
            newPanel.focus()
            applyPanelSelection(bonsplitTabId: newBonsplitTabId, inPane: paneId)
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: newPanel.id,
                previousHostedView: previousHostedView
            )
        }
        startRemoteTerminalNowIfNeeded(newPanel, restoring: panelId != nil)
        return newPanel
    }

    private func remoteTerminalStartupCommand() -> String? {
        guard let command = remoteConfiguration?.terminalStartupCommand?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !command.isEmpty else {
            return nil
        }
        return command
    }

    /// C11-238: the one cwd rule for every new terminal surface in this
    /// workspace (tab, split, agent button, socket/CLI, repair paths).
    /// Precedence: explicit cwd, then the workspace root (skipped when it is no
    /// longer a directory), then the source surface's cwd (the focused surface
    /// when no source is named), then home. Always yields a path, so Ghostty's
    /// inherited config never picks the cwd of a new surface.
    func newSurfaceWorkingDirectory(
        explicit: String?,
        sourcePanelId: UUID?
    ) -> (path: String, source: AgentLaunchWorkingDirectorySource?) {
        // Only stat the root when it can win: an explicit cwd outranks it, and
        // restore and layout specs pass one for every surface they create.
        let hasExplicit = !(explicit?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let usableRoot = hasExplicit ? nil : Self.usableRootDirectory(rootDirectory)
#if DEBUG
        if !hasExplicit, usableRoot == nil, let rootDirectory {
            dlog("workspace.root.missing workspace=\(id.uuidString.prefix(5)) root=\(rootDirectory)")
        }
#endif
        let resolution = AgentLaunchWorkingDirectoryResolver.resolve(
            explicitCwd: explicit,
            workspaceRoot: usableRoot,
            launchingSurfaceCwd: hasExplicit ? nil : inheritedCwdForAgentLaunch(callerPanelId: sourcePanelId)
        )
        return (
            resolution.path ?? FileManager.default.homeDirectoryForCurrentUser.path,
            resolution.source
        )
    }

    /// The cwd the tab-bar agent button and `default-agent launch` start a new
    /// agent in (the pane's terminal is the tier-3 source). Side-effect free,
    /// unlike the launch itself, so the A-button rail is testable.
    func agentLaunchWorkingDirectory(inPane pane: PaneID, explicit: String?) -> String {
        newSurfaceWorkingDirectory(
            explicit: explicit,
            sourcePanelId: terminalPanelForConfigInheritance(inPane: pane)?.id
        ).path
    }

    /// The cwd inherited by a socket-launched agent. Prefer the exact calling
    /// surface when the CLI supplied its runtime identity; otherwise use the
    /// focused terminal. Shell-reported cwd wins over the requested startup cwd,
    /// with the workspace's last-known directory as the compatibility fallback.
    func inheritedCwdForAgentLaunch(callerPanelId: UUID?) -> String? {
        let candidateId = callerPanelId ?? focusedPanelId
        if let candidateId {
            if let reported = panelDirectories[candidateId]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !reported.isEmpty {
                return reported
            }
            if let requested = terminalPanel(for: candidateId)?
                .requestedWorkingDirectory?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !requested.isEmpty {
                return requested
            }
        }
        let fallback = currentDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? nil : fallback
    }

    /// Create a new browser panel split
    /// - Parameter pendingHibernate: C11-25 fix S4+E1. When `true`, the
    ///   panel is constructed natively in `.hibernated` and the initial
    ///   URL navigate is suppressed. Used by `c11 restore` when the plan
    ///   declares `lifecycle_state == "hibernated"` for the surface.
    @discardableResult
    func newBrowserSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        url: URL? = nil,
        preferredProfileID: UUID? = nil,
        sticksAsPreferred: Bool = true,
        focus: Bool = true,
        bypassInsecureHTTPHostOnce: String? = nil,
        pendingHibernate: Bool = false,
        showViewer: ShowViewerSession? = nil,
        operatorOnly: OperatorOnlyBrowser? = nil
    ) -> BrowserPanel? {
        guard let paneId = paneIdForPanel(panelId) else { return nil }

        // Create browser panel
        let browserPanel = BrowserPanel(
            workspaceId: id,
            profileID: resolvedNewBrowserProfileID(
                preferredProfileID: preferredProfileID,
                sourcePanelId: panelId
            ),
            sticksAsPreferred: sticksAsPreferred,
            initialURL: url,
            bypassInsecureHTTPHostOnce: bypassInsecureHTTPHostOnce,
            proxyEndpoint: remoteProxyEndpoint,
            isRemoteWorkspace: isRemoteWorkspace,
            remoteWebsiteDataStoreIdentifier: isRemoteWorkspace ? id : nil,
            pendingHibernate: pendingHibernate,
            showViewer: showViewer,
            operatorOnly: operatorOnly
        )
        panels[browserPanel.id] = browserPanel
        panelTitles[browserPanel.id] = browserPanel.displayTitle

        // Pre-generate the bonsplit tab ID so the mapping exists before the split lands.
        let newBonsplitTab = Bonsplit.Tab(
            title: browserPanel.displayTitle,
            icon: browserPanel.displayIcon,
            kind: PanelKind.browser,
            isDirty: browserPanel.isDirty,
            isLoading: browserPanel.isLoading,
            isPinned: false,
            displayOrdinal: TerminalController.shared.surfaceOrdinal(forSurfaceUUID: browserPanel.id)
        )
        bonsplitTabIdToTabId[newBonsplitTab.id] = browserPanel.id
        let previousFocusedPanelId = focusedPanelId

        // Create the split with the browser tab already present.
        // Mark this split as programmatic so didSplitPane doesn't auto-create a terminal.
        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard bonsplitController.splitPane(paneId, orientation: orientation, withTab: newBonsplitTab, insertFirst: insertFirst) != nil else {
            bonsplitTabIdToTabId.removeValue(forKey: newBonsplitTab.id)
            panels.removeValue(forKey: browserPanel.id)
            panelTitles.removeValue(forKey: browserPanel.id)
            return nil
        }
        if browserPanel.sticksAsPreferred {
            setPreferredBrowserProfileID(browserPanel.profileID)
        }

        // See newTerminalSplit: suppress old view's becomeFirstResponder during reparenting.
        let previousHostedView = focusedTerminalPanel?.hostedView
        if focus {
            previousHostedView?.suppressReparentFocus()
            focusPanel(browserPanel.id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                previousHostedView?.clearSuppressReparentFocus()
            }
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: browserPanel.id,
                previousHostedView: previousHostedView
            )
        }

        installBrowserPanelSubscription(browserPanel)
        browserPanel.setRemoteWorkspaceStatus(browserRemoteWorkspaceStatusSnapshot())

        return browserPanel
    }

    /// Create a new browser surface in the specified pane.
    /// - Parameter focus: nil = focus only if the target pane is already focused (default UI behavior),
    ///                    true = force focus/selection of the new surface,
    ///                    false = never focus (used for internal placeholder repair paths).
    /// - Parameter pendingHibernate: C11-25 fix S4+E1. When `true`, the
    ///   panel is constructed natively in `.hibernated` and the initial
    ///   URL navigate is suppressed. Used by `c11 restore` when the plan
    ///   declares `lifecycle_state == "hibernated"` for the surface.
    @discardableResult
    func newBrowserSurface(
        inPane paneId: PaneID,
        url: URL? = nil,
        focus: Bool? = nil,
        insertAtEnd: Bool = false,
        preferredProfileID: UUID? = nil,
        sticksAsPreferred: Bool = true,
        bypassInsecureHTTPHostOnce: String? = nil,
        panelId: UUID? = nil,
        pendingHibernate: Bool = false,
        createdAt: Date? = Date(),
        showViewer: ShowViewerSession? = nil,
        operatorOnly: OperatorOnlyBrowser? = nil
    ) -> BrowserPanel? {
        let shouldFocusNewPanel = focus ?? (bonsplitController.focusedPaneId == paneId)
        let sourcePanelId = effectiveSelectedPanelId(inPane: paneId)
        let previousFocusedPanelId = focusedPanelId
        let previousHostedView = focusedTerminalPanel?.hostedView

        let browserPanel = BrowserPanel(
            id: panelId,
            createdAt: createdAt,
            workspaceId: id,
            profileID: resolvedNewBrowserProfileID(
                preferredProfileID: preferredProfileID,
                sourcePanelId: sourcePanelId
            ),
            sticksAsPreferred: sticksAsPreferred,
            initialURL: url,
            bypassInsecureHTTPHostOnce: bypassInsecureHTTPHostOnce,
            proxyEndpoint: remoteProxyEndpoint,
            isRemoteWorkspace: isRemoteWorkspace,
            remoteWebsiteDataStoreIdentifier: isRemoteWorkspace ? id : nil,
            pendingHibernate: pendingHibernate,
            showViewer: showViewer,
            operatorOnly: operatorOnly
        )
        panels[browserPanel.id] = browserPanel
        panelTitles[browserPanel.id] = browserPanel.displayTitle

        guard let newBonsplitTabId = bonsplitController.createTab(
            title: TitleFormatting.sidebarLabel(from: browserPanel.displayTitle),
            icon: browserPanel.displayIcon,
            kind: PanelKind.browser,
            isDirty: browserPanel.isDirty,
            isLoading: browserPanel.isLoading,
            isPinned: false,
            displayOrdinal: TerminalController.shared.surfaceOrdinal(forSurfaceUUID: browserPanel.id),
            inPane: paneId
        ) else {
            panels.removeValue(forKey: browserPanel.id)
            panelTitles.removeValue(forKey: browserPanel.id)
            return nil
        }

        bonsplitTabIdToTabId[newBonsplitTabId] = browserPanel.id
        if browserPanel.sticksAsPreferred {
            setPreferredBrowserProfileID(browserPanel.profileID)
        }

        // Keyboard/browser-open paths want "new tab at end" regardless of global new-tab placement.
        if insertAtEnd {
            // Bonsplit takes an insertion index before removing the source tab.
            let targetIndex = bonsplitController.tabs(inPane: paneId).count
            _ = bonsplitController.reorderTab(newBonsplitTabId, toIndex: targetIndex)
        }

        // Match terminal behavior: enforce deterministic selection + focus.
        if shouldFocusNewPanel {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(newBonsplitTabId)
            browserPanel.focus()
            applyPanelSelection(bonsplitTabId: newBonsplitTabId, inPane: paneId)
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: browserPanel.id,
                previousHostedView: previousHostedView
            )
        }

        installBrowserPanelSubscription(browserPanel)
        browserPanel.setRemoteWorkspaceStatus(browserRemoteWorkspaceStatusSnapshot())

        return browserPanel
    }

    func newMarkdownSplit(
        from panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool = false,
        filePath: String? = nil,
        fragment: String? = nil,
        focus: Bool = true,
        remoteShowKey: String? = nil
    ) -> MarkdownPanel? {
        guard let paneId = paneIdForPanel(panelId) else { return nil }

        let markdownPanel = MarkdownPanel(workspaceId: id, filePath: filePath, fragment: fragment, remoteShowKey: remoteShowKey)
        panels[markdownPanel.id] = markdownPanel
        panelTitles[markdownPanel.id] = markdownPanel.displayTitle

        let newBonsplitTab = Bonsplit.Tab(
            title: markdownPanel.displayTitle,
            icon: markdownPanel.displayIcon,
            kind: PanelKind.markdown,
            isDirty: markdownPanel.isDirty,
            isLoading: false,
            isPinned: false,
            displayOrdinal: TerminalController.shared.surfaceOrdinal(forSurfaceUUID: markdownPanel.id)
        )
        bonsplitTabIdToTabId[newBonsplitTab.id] = markdownPanel.id
        let previousFocusedPanelId = focusedPanelId

        isProgrammaticSplit = true
        defer { isProgrammaticSplit = false }
        guard bonsplitController.splitPane(paneId, orientation: orientation, withTab: newBonsplitTab, insertFirst: insertFirst) != nil else {
            bonsplitTabIdToTabId.removeValue(forKey: newBonsplitTab.id)
            panels.removeValue(forKey: markdownPanel.id)
            panelTitles.removeValue(forKey: markdownPanel.id)
            return nil
        }

        let previousHostedView = focusedTerminalPanel?.hostedView
        if focus {
            previousHostedView?.suppressReparentFocus()
            focusPanel(markdownPanel.id)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                previousHostedView?.clearSuppressReparentFocus()
            }
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: markdownPanel.id,
                previousHostedView: previousHostedView
            )
        }

        installMarkdownPanelSubscription(markdownPanel)
        return markdownPanel
    }

    @discardableResult
    func newMarkdownPanel(
        inPane paneId: PaneID,
        filePath: String? = nil,
        fragment: String? = nil,
        focus: Bool? = nil,
        panelId: UUID? = nil,
        createdAt: Date? = Date(),
        initialNavigationOrigin: MarkdownNavigationOrigin = .agentCLI,
        initialNavigationScopeRootPath: String? = nil,
        remoteShowKey: String? = nil
    ) -> MarkdownPanel? {
        let shouldFocusNewPanel = focus ?? (bonsplitController.focusedPaneId == paneId)
        let previousFocusedPanelId = focusedPanelId
        let previousHostedView = focusedTerminalPanel?.hostedView

        let markdownPanel = MarkdownPanel(
            id: panelId,
            createdAt: createdAt,
            workspaceId: id,
            filePath: filePath,
            fragment: fragment,
            initialNavigationOrigin: initialNavigationOrigin,
            initialNavigationScopeRootPath: initialNavigationScopeRootPath,
            remoteShowKey: remoteShowKey
        )
        panels[markdownPanel.id] = markdownPanel
        panelTitles[markdownPanel.id] = markdownPanel.displayTitle

        guard let newBonsplitTabId = bonsplitController.createTab(
            title: TitleFormatting.sidebarLabel(from: markdownPanel.displayTitle),
            icon: markdownPanel.displayIcon,
            kind: PanelKind.markdown,
            isDirty: markdownPanel.isDirty,
            isLoading: false,
            isPinned: false,
            displayOrdinal: TerminalController.shared.surfaceOrdinal(forSurfaceUUID: markdownPanel.id),
            inPane: paneId
        ) else {
            panels.removeValue(forKey: markdownPanel.id)
            panelTitles.removeValue(forKey: markdownPanel.id)
            return nil
        }

        bonsplitTabIdToTabId[newBonsplitTabId] = markdownPanel.id
        if shouldFocusNewPanel {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(newBonsplitTabId)
            applyPanelSelection(bonsplitTabId: newBonsplitTabId, inPane: paneId)
        } else {
            preserveFocusAfterNonFocusSplit(
                preferredPanelId: previousFocusedPanelId,
                splitPanelId: markdownPanel.id,
                previousHostedView: previousHostedView
            )
        }

        installMarkdownPanelSubscription(markdownPanel)
        return markdownPanel
    }

    /// Retire a graph displaced by session restore, even when external callers
    /// still retain it. ID-keyed cleanup must finish before its replacement is
    /// constructed. Normal close's notifications/last-workspace policy do not apply.
    /// `closedForGood` when the restore does not bring this workspace back (the
    /// launch placeholder): its empty mailbox folder goes too.
    func retireForSessionRestore(closedForGood: Bool = false) {
        if closedForGood {
            retireMailboxForGood()
        } else {
            mailboxDispatcher?.stop()
            mailboxDispatcher = nil
        }
        teardownRemoteConnection()
        owningWorkspaceManager = nil
        teardownAllPanels(markPanelsClosedForGood: false)
    }

    /// Tear down all panels in this workspace, freeing their Ghostty surfaces.
    /// Called before the workspace is removed from TabManager to ensure child
    /// processes receive SIGHUP even if ARC deallocation is delayed.
    func teardownAllPanels(
        markPanelsClosedForGood: Bool = true,
        endingSessions endOrigin: HCEndOrigin? = nil
    ) {
        // Retired workspace instances may remain retained across restore. Stop
        // their binding before a replacement can register the same UUID.
        missionBinding.setRoot(nil)
        workspaceMetadataObserver = nil
        emitWorkspaceTeardownEvents()
        // C11H-24: only an explicit workspace/window close passes an origin.
        // Restore retirement and every other teardown detach.
        if let endOrigin {
            endSessionsForExplicitClose(panelIds: Array(panels.keys), origin: endOrigin)
        }

        // Drain every pending pane interaction with .dismissed FIRST so any
        // in-flight presentConfirmClose / presentTextInput / socket pane.confirm
        // continuation resumes before the panel state disappears. Skipping this
        // leaks CheckedContinuations and blocks socket worker threads forever
        // (synthesis-standard §1.1, synthesis-critical §1.3).
        paneInteractionRuntime.clearAll()
        areaCloseInteractionRuntime.clearAll()
        areaCloseOverlayController.cleanup()
        workspaceCloseInteractionRuntime.clear()
        workspaceCloseOverlayController.cleanup()

        // CMUX-10: cancel every persistent-flash timer + manifest entry so
        // teardown does not leak repeating timers or stale `flash_state`
        // metadata. Must precede `panels.removeAll` since the cancel path
        // is keyed on panel id.
        cancelAllPersistentFlashes()

        let panelEntries = Array(panels)
        let closedPanelIds = Set(panelEntries.map { $0.key })
        for (panelId, panel) in panelEntries {
            panelSubscriptions.removeValue(forKey: panelId)
            PortScanner.shared.unregisterPanel(workspaceId: id, panelId: panelId)
            AgentDetector.shared.unregister(workspaceId: id, panelId: panelId)
            if !markPanelsClosedForGood, let terminal = panel as? TerminalPanel {
                terminal.detachForSessionRestore()
            } else {
                panel.close()
            }
            // C11-243: workspace teardown; these panels are gone.
            PanelSeenTracker.shared.forget(panelId: panelId)
            // C11-400: and off the mailbox reconcile with them.
            MailboxBadgeStore.shared.forget(panelId: panelId)
        }
        if markPanelsClosedForGood {
            PanelLineage.shared.panelsClosedForGood(closedPanelIds)
        }

        panels.removeAll(keepingCapacity: false)
        bonsplitTabIdToTabId.removeAll(keepingCapacity: false)
        panelSubscriptions.removeAll(keepingCapacity: false)
        pruneSurfaceMetadata(validSurfaceIds: [])
        WorkspaceMetadataStore.shared.removeWorkspace(workspaceId: id)
        restoredTerminalScrollbackByPanelId.removeAll(keepingCapacity: false)
        terminalInheritanceFontPointsByPanelId.removeAll(keepingCapacity: false)
        lastTerminalConfigInheritancePanelId = nil
        lastTerminalConfigInheritanceFontPoints = nil
    }

    private var didEmitWorkspaceClose = false

    private func emitWorkspaceTeardownEvents() {
        guard !didEmitWorkspaceClose else { return }
        didEmitWorkspaceClose = true
        let remaining = lastKnownPanelIds
        lastKnownPanelIds.removeAll()
        EventEmitter.shared.emitWorkspaceClosed(workspace: id, title: title, remainingPanels: remaining)
    }

    /// Close a panel.
    /// Returns true when a bonsplit tab close request was issued.
    func closePanel(_ panelId: UUID, force: Bool = false) -> Bool {
        if let bonsplitTabId = bonsplitTabIdFromTabId(panelId) {
            if force {
                forceCloseBonsplitTabIds.insert(bonsplitTabId)
            }
            // Close the tab in bonsplit (this triggers delegate callback)
            return bonsplitController.closeTab(bonsplitTabId)
        }

        // Mapping can transiently drift during split-tree mutations. If the target panel is
        // currently focused (or is the active terminal first responder), close whichever tab
        // bonsplit marks selected in that focused pane.
        let firstResponderPanelId = firstResponderPanelIdForTesting ?? cmuxOwningGhosttyView(
            for: NSApp.keyWindow?.firstResponder ?? NSApp.mainWindow?.firstResponder
        )?.terminalSurface?.id
        let targetIsActive = focusedPanelId == panelId || firstResponderPanelId == panelId
        guard targetIsActive,
              let focusedPane = bonsplitController.focusedPaneId,
              let selected = bonsplitController.selectedTab(inPane: focusedPane) else {
#if DEBUG
            dlog(
                "surface.close.fallback.skip panel=\(panelId.uuidString.prefix(5)) " +
                "focusedPanel=\(focusedPanelId?.uuidString.prefix(5) ?? "nil") " +
                "firstResponderPanel=\(firstResponderPanelId?.uuidString.prefix(5) ?? "nil") " +
                "focusedPane=\(bonsplitController.focusedPaneId?.id.uuidString.prefix(5) ?? "nil")"
            )
#endif
            return false
        }

        if force {
            forceCloseBonsplitTabIds.insert(selected.id)
        }
        let closed = bonsplitController.closeTab(selected.id)
#if DEBUG
        dlog(
            "surface.close.fallback panel=\(panelId.uuidString.prefix(5)) " +
            "selectedTab=\(String(describing: selected.id).prefix(5)) " +
            "closed=\(closed ? 1 : 0)"
        )
#endif
        return closed
    }

    func paneId(forPanelId panelId: UUID) -> PaneID? {
        guard let bonsplitTabId = bonsplitTabIdFromTabId(panelId) else { return nil }
        return bonsplitController.allPaneIds.first { paneId in
            bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == bonsplitTabId })
        }
    }

    func indexInPane(forPanelId panelId: UUID) -> Int? {
        guard let bonsplitTabId = bonsplitTabIdFromTabId(panelId),
              let paneId = paneId(forPanelId: panelId) else { return nil }
        return bonsplitController.tabs(inPane: paneId).firstIndex(where: { $0.id == bonsplitTabId })
    }

    /// The area a `markdown open` or markdown `show` from this panel should join: any view
    /// area (browsers and markdown, mixed or not), chosen by `ViewerAreaPolicy`. A nil
    /// result means the workspace has no view area, so split beside the panel instead.
    /// Joining keeps repeated opens from halving the source area again and again.
    func preferredMarkdownTargetPane(fromPanelId panelId: UUID) -> PaneID? {
        preferredViewerPane(fromPanelId: panelId, kind: .markdown)
    }

    /// True when the area holds at least one panel and every panel in it is a viewer
    /// (browser or markdown). Such an area is where the operator reads.
    func isViewOnlyPane(_ paneId: PaneID) -> Bool {
        let tabs = bonsplitController.tabs(inPane: paneId)
        return !tabs.isEmpty && tabs.allSatisfy { tab in
            guard let panelId = bonsplitTabIdToTabId[tab.id] else { return false }
            return panels[panelId] is BrowserPanel || panels[panelId] is MarkdownPanel
        }
    }

    /// The view area a viewer opened from `panelId` joins, or nil when the workspace has none.
    func preferredViewerPane(fromPanelId panelId: UUID, kind: ViewerAreaPolicy.ViewerKind) -> PaneID? {
        let paneIds = bonsplitController.allPaneIds
        let frames = Dictionary(
            bonsplitController.layoutSnapshot().panes.map { ($0.paneId, $0.frame) },
            uniquingKeysWith: { first, _ in first }
        )
        func rect(_ pane: PaneID) -> CGRect? {
            frames[pane.id.uuidString].map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
        }
        let areas = paneIds.map { pane -> ViewerAreaPolicy.Area in
            let panelIds = bonsplitController.tabs(inPane: pane).compactMap { bonsplitTabIdToTabId[$0.id] }
            var kinds = Set<ViewerAreaPolicy.ViewerKind>()
            for id in panelIds {
                if panels[id] is BrowserPanel { kinds.insert(.browser) }
                if panels[id] is MarkdownPanel { kinds.insert(.markdown) }
            }
            return ViewerAreaPolicy.Area(
                id: pane.id,
                isViewOnly: isViewOnlyPane(pane),
                kinds: kinds,
                holdsViewerAnchoredOnSource: panelIds.contains {
                    browserPanelAnchors[$0] == panelId || markdownDocAnchors[$0] == panelId
                },
                frame: rect(pane) ?? .zero
            )
        }
        let chosen = ViewerAreaPolicy.target(
            kind: kind,
            sourceFrame: paneId(forPanelId: panelId).flatMap(rect),
            rightNeighbor: preferredBrowserTargetPane(fromPanelId: panelId)?.id,
            areas: areas
        )
        return chosen.flatMap { id in paneIds.first { $0.id == id } }
    }

    /// Doc panel id -> the panel `markdown open` placed it beside. In memory only;
    /// after a restart placement falls back to the right-neighbor check.
    var markdownDocAnchors: [UUID: UUID] = [:]

    /// Browser panel id -> the panel `browser open` or `show` placed it beside. In memory only.
    var browserPanelAnchors: [UUID: UUID] = [:]

    /// The area a `browser open` or browser `show` from this panel should join: any view
    /// area, chosen by `ViewerAreaPolicy`. Never an area holding a terminal.
    func preferredBrowserOpenPane(fromPanelId panelId: UUID) -> PaneID? {
        preferredViewerPane(fromPanelId: panelId, kind: .browser)
    }

    /// Returns the nearest right-side sibling pane for browser placement.
    /// The search is local to the source pane's ancestry in the split tree:
    /// use the closest horizontal ancestor where the source is in the first (left) branch.
    func preferredBrowserTargetPane(fromPanelId panelId: UUID) -> PaneID? {
        guard let sourcePane = paneId(forPanelId: panelId) else { return nil }
        let sourcePaneId = sourcePane.id.uuidString
        let tree = bonsplitController.treeSnapshot()
        guard let path = browserPathToArea(targetPaneId: sourcePaneId, node: tree) else { return nil }

        let layout = bonsplitController.layoutSnapshot()
        let paneFrameById = Dictionary(uniqueKeysWithValues: layout.panes.map { ($0.paneId, $0.frame) })
        let sourceFrame = paneFrameById[sourcePaneId]
        let sourceCenterY = sourceFrame.map { $0.y + ($0.height * 0.5) } ?? 0
        let sourceRightX = sourceFrame.map { $0.x + $0.width } ?? 0

        for crumb in path {
            guard crumb.split.orientation == "horizontal", crumb.branch == .first else { continue }
            var candidateNodes: [ExternalPaneNode] = []
            browserCollectPaneNodes(node: crumb.split.second, into: &candidateNodes)
            if candidateNodes.isEmpty { continue }

            let sorted = candidateNodes.sorted { lhs, rhs in
                let lhsDy = abs((lhs.frame.y + (lhs.frame.height * 0.5)) - sourceCenterY)
                let rhsDy = abs((rhs.frame.y + (rhs.frame.height * 0.5)) - sourceCenterY)
                if lhsDy != rhsDy { return lhsDy < rhsDy }

                let lhsDx = abs(lhs.frame.x - sourceRightX)
                let rhsDx = abs(rhs.frame.x - sourceRightX)
                if lhsDx != rhsDx { return lhsDx < rhsDx }

                if lhs.frame.x != rhs.frame.x { return lhs.frame.x < rhs.frame.x }
                return lhs.id < rhs.id
            }

            for candidate in sorted {
                guard let candidateUUID = UUID(uuidString: candidate.id),
                      candidateUUID != sourcePane.id,
                      let pane = bonsplitController.allPaneIds.first(where: { $0.id == candidateUUID }) else {
                    continue
                }
                return pane
            }
        }

        return nil
    }

    /// Returns the top-right pane in the current split tree.
    /// When a workspace is already split, sidebar PR opens should reuse an existing pane
    /// instead of creating additional right splits.
    func topRightBrowserReusePane() -> PaneID? {
        let paneIds = bonsplitController.allPaneIds
        guard paneIds.count > 1 else { return nil }

        let paneById = Dictionary(uniqueKeysWithValues: paneIds.map { ($0.id.uuidString, $0) })
        var paneBounds: [String: CGRect] = [:]
        browserCollectNormalizedPaneBounds(
            node: bonsplitController.treeSnapshot(),
            availableRect: CGRect(x: 0, y: 0, width: 1, height: 1),
            into: &paneBounds
        )

        guard !paneBounds.isEmpty else {
            return paneIds.sorted { $0.id.uuidString < $1.id.uuidString }.first
        }

        let epsilon = 0.000_1
        let rightMostX = paneBounds.values.map(\.maxX).max() ?? 0

        let sortedCandidates = paneBounds
            .filter { _, rect in abs(rect.maxX - rightMostX) <= epsilon }
            .sorted { lhs, rhs in
                if abs(lhs.value.minY - rhs.value.minY) > epsilon {
                    return lhs.value.minY < rhs.value.minY
                }
                if abs(lhs.value.minX - rhs.value.minX) > epsilon {
                    return lhs.value.minX > rhs.value.minX
                }
                return lhs.key < rhs.key
            }

        for candidate in sortedCandidates {
            if let pane = paneById[candidate.key] {
                return pane
            }
        }

        return paneIds.sorted { $0.id.uuidString < $1.id.uuidString }.first
    }

    private enum BrowserAreaBranch {
        case first
        case second
    }

    private struct BrowserAreaBreadcrumb {
        let split: ExternalSplitNode
        let branch: BrowserAreaBranch
    }

    private func browserPathToArea(targetPaneId: String, node: ExternalTreeNode) -> [BrowserAreaBreadcrumb]? {
        switch node {
        case .pane(let paneNode):
            return paneNode.id == targetPaneId ? [] : nil
        case .split(let splitNode):
            if var path = browserPathToArea(targetPaneId: targetPaneId, node: splitNode.first) {
                path.append(BrowserAreaBreadcrumb(split: splitNode, branch: .first))
                return path
            }
            if var path = browserPathToArea(targetPaneId: targetPaneId, node: splitNode.second) {
                path.append(BrowserAreaBreadcrumb(split: splitNode, branch: .second))
                return path
            }
            return nil
        }
    }

    private func browserCollectPaneNodes(node: ExternalTreeNode, into output: inout [ExternalPaneNode]) {
        switch node {
        case .pane(let paneNode):
            output.append(paneNode)
        case .split(let splitNode):
            browserCollectPaneNodes(node: splitNode.first, into: &output)
            browserCollectPaneNodes(node: splitNode.second, into: &output)
        }
    }

    private func browserCollectNormalizedPaneBounds(
        node: ExternalTreeNode,
        availableRect: CGRect,
        into output: inout [String: CGRect]
    ) {
        switch node {
        case .pane(let paneNode):
            output[paneNode.id] = availableRect
        case .split(let splitNode):
            let divider = min(max(splitNode.dividerPosition, 0), 1)
            let firstRect: CGRect
            let secondRect: CGRect

            if splitNode.orientation.lowercased() == "vertical" {
                // Stacked split: first = top, second = bottom
                firstRect = CGRect(
                    x: availableRect.minX,
                    y: availableRect.minY,
                    width: availableRect.width,
                    height: availableRect.height * divider
                )
                secondRect = CGRect(
                    x: availableRect.minX,
                    y: availableRect.minY + (availableRect.height * divider),
                    width: availableRect.width,
                    height: availableRect.height * (1 - divider)
                )
            } else {
                // Side-by-side split: first = left, second = right
                firstRect = CGRect(
                    x: availableRect.minX,
                    y: availableRect.minY,
                    width: availableRect.width * divider,
                    height: availableRect.height
                )
                secondRect = CGRect(
                    x: availableRect.minX + (availableRect.width * divider),
                    y: availableRect.minY,
                    width: availableRect.width * (1 - divider),
                    height: availableRect.height
                )
            }

            browserCollectNormalizedPaneBounds(node: splitNode.first, availableRect: firstRect, into: &output)
            browserCollectNormalizedPaneBounds(node: splitNode.second, availableRect: secondRect, into: &output)
        }
    }

    private struct BrowserCloseFallbackPlan {
        let orientation: SplitOrientation
        let insertFirst: Bool
        let anchorPaneId: UUID?
    }

    private func stageClosedBrowserRestoreSnapshotIfNeeded(for bonsplitTab: Bonsplit.Tab, inPane pane: PaneID) {
        // C11H-353: a `c11 show` viewer is never offered for reopen. Reopened,
        // it would be an ordinary panel with the operator's profile, script
        // on and no show guard; a local one would lose its scheme handler and
        // store anyway. The agent shows it again instead.
        guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id),
              let browserPanel = browserPanel(for: panelId),
              !browserPanel.refusesAutomation,
              let bonsplitTabIndex = bonsplitController.tabs(inPane: pane).firstIndex(where: { $0.id == bonsplitTab.id }) else {
            pendingClosedBrowserRestoreSnapshots.removeValue(forKey: bonsplitTab.id)
            return
        }

        let fallbackPlan = browserCloseFallbackPlan(
            forPaneId: pane.id.uuidString,
            in: bonsplitController.treeSnapshot()
        )
        let resolvedURL = browserPanel.currentURL
            ?? browserPanel.preferredURLStringForOmnibar().flatMap(URL.init(string:))

        pendingClosedBrowserRestoreSnapshots[bonsplitTab.id] = ClosedBrowserPanelRestoreSnapshot(
            workspaceId: id,
            url: resolvedURL,
            profileID: browserPanel.profileID,
            originalPaneId: pane.id,
            originalPanelIndex: bonsplitTabIndex,
            fallbackSplitOrientation: fallbackPlan?.orientation,
            fallbackSplitInsertFirst: fallbackPlan?.insertFirst ?? false,
            fallbackAnchorPaneId: fallbackPlan?.anchorPaneId
        )
    }

    private func clearStagedClosedBrowserRestoreSnapshot(for bonsplitTabId: TabID) {
        pendingClosedBrowserRestoreSnapshots.removeValue(forKey: bonsplitTabId)
    }

    private func browserCloseFallbackPlan(
        forPaneId targetPaneId: String,
        in node: ExternalTreeNode
    ) -> BrowserCloseFallbackPlan? {
        switch node {
        case .pane:
            return nil
        case .split(let splitNode):
            if case .pane(let firstPane) = splitNode.first, firstPane.id == targetPaneId {
                return BrowserCloseFallbackPlan(
                    orientation: splitNode.orientation.lowercased() == "vertical" ? .vertical : .horizontal,
                    insertFirst: true,
                    anchorPaneId: browserNearestPaneId(
                        in: splitNode.second,
                        targetCenter: browserPaneCenter(firstPane)
                    )
                )
            }

            if case .pane(let secondPane) = splitNode.second, secondPane.id == targetPaneId {
                return BrowserCloseFallbackPlan(
                    orientation: splitNode.orientation.lowercased() == "vertical" ? .vertical : .horizontal,
                    insertFirst: false,
                    anchorPaneId: browserNearestPaneId(
                        in: splitNode.first,
                        targetCenter: browserPaneCenter(secondPane)
                    )
                )
            }

            if let nested = browserCloseFallbackPlan(forPaneId: targetPaneId, in: splitNode.first) {
                return nested
            }
            return browserCloseFallbackPlan(forPaneId: targetPaneId, in: splitNode.second)
        }
    }

    private func browserPaneCenter(_ pane: ExternalPaneNode) -> (x: Double, y: Double) {
        (
            x: pane.frame.x + (pane.frame.width * 0.5),
            y: pane.frame.y + (pane.frame.height * 0.5)
        )
    }

    private func browserNearestPaneId(
        in node: ExternalTreeNode,
        targetCenter: (x: Double, y: Double)?
    ) -> UUID? {
        var panes: [ExternalPaneNode] = []
        browserCollectPaneNodes(node: node, into: &panes)
        guard !panes.isEmpty else { return nil }

        let bestPane: ExternalPaneNode?
        if let targetCenter {
            bestPane = panes.min { lhs, rhs in
                let lhsCenter = browserPaneCenter(lhs)
                let rhsCenter = browserPaneCenter(rhs)
                let lhsDistance = pow(lhsCenter.x - targetCenter.x, 2) + pow(lhsCenter.y - targetCenter.y, 2)
                let rhsDistance = pow(rhsCenter.x - targetCenter.x, 2) + pow(rhsCenter.y - targetCenter.y, 2)
                if lhsDistance != rhsDistance {
                    return lhsDistance < rhsDistance
                }
                return lhs.id < rhs.id
            }
        } else {
            bestPane = panes.first
        }

        guard let bestPane else { return nil }
        return UUID(uuidString: bestPane.id)
    }

    /// C11H-103 (L4 amendment, condition 4): a returning orphan is a NEW panel
    /// at the end of this workspace's last area. It never splits and never
    /// reorders the saved layout, and it takes its title.
    @discardableResult
    /// C11H-363: a recovered terminal goes home on the machine it runs on.
    func addReturningTerminal(_ recovery: HCRecoveredTerminalPlanner.Recovery, title: String?) -> TerminalPanel? {
        addReturningTerminal(panelID: recovery.identity.panelID, title: title, machine: recovery.machineRequest)
    }

    /// C11H-363: a recovered terminal joins the Recovered workspace on the
    /// machine it runs on.
    func addRecoveredTerminal(_ recovery: HCRecoveredTerminalPlanner.Recovery, inPane area: PaneID) -> TerminalPanel? {
        newTerminalSurface(inPane: area, focus: false, panelId: recovery.identity.panelID, machine: recovery.machineRequest)
    }

    func addReturningTerminal(panelID: UUID, title: String?, machine: HCMachineRequest = .local) -> TerminalPanel? {
        guard let area = bonsplitController.allPaneIds.last,
              let panel = newTerminalSurface(inPane: area, focus: false, panelId: panelID, machine: machine) else { return nil }
        let count = bonsplitController.tabs(inPane: area).count
        if let tab = bonsplitTabIdFromTabId(panelID),
           bonsplitController.tabs(inPane: area).last?.id != tab, count > 0 {
            _ = moveSurface(panelId: panelID, toPane: area, atIndex: count - 1, focus: false)
        }
        if let title { setPanelCustomTitle(panelId: panelID, title: title) }
        return panel
    }

    @discardableResult
    func moveSurface(panelId: UUID, toPane paneId: PaneID, atIndex index: Int? = nil, focus: Bool = true) -> Bool {
        guard let bonsplitTabId = bonsplitTabIdFromTabId(panelId) else { return false }
        guard bonsplitController.allPaneIds.contains(paneId) else { return false }
        guard bonsplitController.moveTab(bonsplitTabId, toPane: paneId, atIndex: index) else { return false }

        if focus {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(bonsplitTabId)
            focusPanel(panelId)
        } else {
            scheduleFocusReconcile()
        }
        scheduleTerminalGeometryReconcile()
        return true
    }

    @discardableResult
    func reorderSurface(panelId: UUID, toIndex index: Int) -> Bool {
        guard let bonsplitTabId = bonsplitTabIdFromTabId(panelId) else { return false }
        guard bonsplitController.reorderTab(bonsplitTabId, toIndex: index) else { return false }

        if let paneId = paneId(forPanelId: panelId) {
            applyPanelSelection(bonsplitTabId: bonsplitTabId, inPane: paneId)
        } else {
            scheduleFocusReconcile()
        }
        scheduleTerminalGeometryReconcile()
        return true
    }

    func detachPanel(panelId: UUID) -> DetachedPanelTransfer? {
        guard let bonsplitTabId = bonsplitTabIdFromTabId(panelId) else { return nil }
        guard panels[panelId] != nil else { return nil }
#if DEBUG
        let detachStart = ProcessInfo.processInfo.systemUptime
        dlog(
            "split.detach.begin ws=\(id.uuidString.prefix(5)) panel=\(panelId.uuidString.prefix(5)) " +
            "tab=\(bonsplitTabId.uuid.uuidString.prefix(5)) activeDetachTxn=\(activeDetachCloseTransactions) " +
            "pendingDetached=\(pendingDetachedSurfaces.count)"
        )
#endif

        detachingBonsplitTabIds.insert(bonsplitTabId)
        forceCloseBonsplitTabIds.insert(bonsplitTabId)
        activeDetachCloseTransactions += 1
        defer { activeDetachCloseTransactions = max(0, activeDetachCloseTransactions - 1) }
        guard bonsplitController.closeTab(bonsplitTabId) else {
            detachingBonsplitTabIds.remove(bonsplitTabId)
            pendingDetachedSurfaces.removeValue(forKey: bonsplitTabId)
            forceCloseBonsplitTabIds.remove(bonsplitTabId)
#if DEBUG
            dlog(
                "split.detach.fail ws=\(id.uuidString.prefix(5)) panel=\(panelId.uuidString.prefix(5)) " +
                "tab=\(bonsplitTabId.uuid.uuidString.prefix(5)) reason=closeTabRejected elapsedMs=\(debugElapsedMs(since: detachStart))"
            )
#endif
            return nil
        }

        let detached = pendingDetachedSurfaces.removeValue(forKey: bonsplitTabId)
#if DEBUG
        dlog(
            "split.detach.end ws=\(id.uuidString.prefix(5)) panel=\(panelId.uuidString.prefix(5)) " +
            "tab=\(bonsplitTabId.uuid.uuidString.prefix(5)) transfer=\(detached != nil ? 1 : 0) " +
            "elapsedMs=\(debugElapsedMs(since: detachStart))"
        )
#endif
        return detached
    }

    @discardableResult
    func attachDetachedPanel(
        _ detached: DetachedPanelTransfer,
        inPane paneId: PaneID,
        atIndex index: Int? = nil,
        focus: Bool = true
    ) -> UUID? {
#if DEBUG
        let attachStart = ProcessInfo.processInfo.systemUptime
        dlog(
            "split.attach.begin ws=\(id.uuidString.prefix(5)) panel=\(detached.panelId.uuidString.prefix(5)) " +
            "pane=\(paneId.id.uuidString.prefix(5)) index=\(index.map(String.init) ?? "nil") focus=\(focus ? 1 : 0)"
        )
#endif
        guard bonsplitController.allPaneIds.contains(paneId) else {
#if DEBUG
            dlog(
                "split.attach.fail ws=\(id.uuidString.prefix(5)) panel=\(detached.panelId.uuidString.prefix(5)) " +
                "reason=invalidPane elapsedMs=\(debugElapsedMs(since: attachStart))"
            )
#endif
            return nil
        }
        guard panels[detached.panelId] == nil else {
#if DEBUG
            dlog(
                "split.attach.fail ws=\(id.uuidString.prefix(5)) panel=\(detached.panelId.uuidString.prefix(5)) " +
                "reason=panelExists elapsedMs=\(debugElapsedMs(since: attachStart))"
            )
#endif
            return nil
        }

        panels[detached.panelId] = detached.panel
        // C11H-103: a moved terminal's home is its new workspace.
        if detached.panel is TerminalPanel {
            HCOwnerLabelSync.shared.note(panelID: detached.panelId, labels: [HCOwnerLabels.workspace: id.uuidString])
        }
        PanelMetadataStore.shared.restoreFromSnapshot(
            workspaceId: id,
            surfaceId: detached.panelId,
            values: detached.metadata.values,
            sources: detached.metadata.sources
        )
        if let terminalPanel = detached.panel as? TerminalPanel {
            terminalPanel.updateWorkspaceId(id)
            followHCRemoteStatus(terminalPanel)
        } else if let browserPanel = detached.panel as? BrowserPanel {
            browserPanel.reattachToWorkspace(
                id,
                isRemoteWorkspace: isRemoteWorkspace,
                remoteWebsiteDataStoreIdentifier: isRemoteWorkspace ? id : nil,
                proxyEndpoint: remoteProxyEndpoint,
                remoteStatus: browserRemoteWorkspaceStatusSnapshot()
            )
            installBrowserPanelSubscription(browserPanel)
        }

        if let directory = detached.directory {
            panelDirectories[detached.panelId] = directory
        }
        if let cachedTitle = detached.cachedTitle {
            panelTitles[detached.panelId] = cachedTitle
        }
        if let customTitle = detached.customTitle {
            panelCustomTitles[detached.panelId] = customTitle
        }
        if let customColor = detached.customColor {
            panelCustomColors[detached.panelId] = customColor
        } else {
            panelCustomColors.removeValue(forKey: detached.panelId)
        }
        if detached.isPinned {
            pinnedPanelIds.insert(detached.panelId)
        } else {
            pinnedPanelIds.remove(detached.panelId)
        }
        if detached.manuallyUnread {
            manualUnreadPanelIds.insert(detached.panelId)
            manualUnreadMarkedAt[detached.panelId] = .distantPast
        } else {
            manualUnreadPanelIds.remove(detached.panelId)
            manualUnreadMarkedAt.removeValue(forKey: detached.panelId)
        }
        if let entered = detached.panelSheetStatusEntered {
            panelSheetStatusEntered[detached.panelId] = entered
        }
        if let edge = detached.shellEdgeAt {
            panelShellEdgeAt[detached.panelId] = edge
        }
        if let ttyName = detached.ttyName {
            panelTTYNames[detached.panelId] = ttyName
        }
        if let derivedActivity = detached.derivedActivity {
            derivedActivityByPanel[detached.panelId] = derivedActivity
        } else {
            derivedActivityByPanel.removeValue(forKey: detached.panelId)
        }
        // Project the restored flag and delegation without attention events:
        // nothing was raised. The local cache is set directly, as on session
        // restore, for a workspace the service lookup cannot find.
        PanelAttentionService.shared.syncFromMetadata(workspaceId: id, surfaceId: detached.panelId)
        setAttentionSnapshot(
            PanelMetadataStore.shared.attentionSnapshot(workspaceId: id, surfaceId: detached.panelId),
            forSurface: detached.panelId
        )
        if detached.isAgentCold {
            coldAgentSurfaceIds.insert(detached.panelId)
        } else {
            coldAgentSurfaceIds.remove(detached.panelId)
        }
        if let detectedTerminalType = detached.detectedTerminalType {
            detectedTerminalTypesByPanel[detached.panelId] = detectedTerminalType
        } else {
            detectedTerminalTypesByPanel.removeValue(forKey: detached.panelId)
        }

        guard let newBonsplitTabId = bonsplitController.createTab(
            title: TitleFormatting.sidebarLabel(from: detached.title),
            hasCustomTitle: detached.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
            icon: detached.icon,
            iconImageData: detached.iconImageData,
            kind: detached.kind,
            isDirty: detached.panel.isDirty,
            showsNotificationBadge: detached.manuallyUnread,
            isLoading: detached.isLoading,
            isPinned: detached.isPinned,
            customColorHex: detached.customColor,
            badgeGlyph: detached.panelIcon,
            displayOrdinal: TerminalController.shared.surfaceOrdinal(forSurfaceUUID: detached.panelId),
            activityState: detached.activityState,
            activityPresentation: resolvedSurfacePanelActivityPresentation(
                panelId: detached.panelId,
                activityState: detached.activityState
            ),
            inPane: paneId
        ) else {
            // The caller rolls the transfer back elsewhere: still a move.
            movingPanelIds.insert(detached.panelId)
            panels.removeValue(forKey: detached.panelId)
            movingPanelIds.remove(detached.panelId)
            panelDirectories.removeValue(forKey: detached.panelId)
            panelTitles.removeValue(forKey: detached.panelId)
            panelCustomTitles.removeValue(forKey: detached.panelId)
            panelCustomColors.removeValue(forKey: detached.panelId)
            pinnedPanelIds.remove(detached.panelId)
            manualUnreadPanelIds.remove(detached.panelId)
            manualUnreadMarkedAt.removeValue(forKey: detached.panelId)
            derivedActivityByPanel.removeValue(forKey: detached.panelId)
            coldAgentSurfaceIds.remove(detached.panelId)
            detectedTerminalTypesByPanel.removeValue(forKey: detached.panelId)
            panelTTYNames.removeValue(forKey: detached.panelId)
            PanelAttentionService.shared.detach(workspaceId: id, surfaceId: detached.panelId)
            panelSubscriptions.removeValue(forKey: detached.panelId)
#if DEBUG
            dlog(
                "split.attach.fail ws=\(id.uuidString.prefix(5)) panel=\(detached.panelId.uuidString.prefix(5)) " +
                "reason=createTabFailed elapsedMs=\(debugElapsedMs(since: attachStart))"
            )
#endif
            return nil
        }

        bonsplitTabIdToTabId[newBonsplitTabId] = detached.panelId
        attachMailboxState(detached.mailbox, surfaceId: detached.panelId)
        if let ttyName = detached.ttyName {
            // Detach unregistered both under the source workspace.
            PortScanner.shared.registerTTY(workspaceId: id, panelId: detached.panelId, ttyName: ttyName)
            AgentDetector.shared.registerTTY(workspaceId: id, panelId: detached.panelId, ttyName: ttyName)
        }
        if let index {
            _ = bonsplitController.reorderTab(newBonsplitTabId, toIndex: index)
        }
        syncPinnedStateForPanel(newBonsplitTabId, panelId: detached.panelId)
        syncSurfacePanelActivityStateForPanel(detached.panelId)
        normalizePinnedPanels(in: paneId)

        if focus {
            bonsplitController.focusPane(paneId)
            bonsplitController.selectTab(newBonsplitTabId)
            detached.panel.focus()
            applyPanelSelection(bonsplitTabId: newBonsplitTabId, inPane: paneId)
        } else {
            scheduleFocusReconcile()
        }
        scheduleTerminalGeometryReconcile()

#if DEBUG
        dlog(
            "split.attach.end ws=\(id.uuidString.prefix(5)) panel=\(detached.panelId.uuidString.prefix(5)) " +
            "tab=\(newBonsplitTabId.uuid.uuidString.prefix(5)) pane=\(paneId.id.uuidString.prefix(5)) " +
            "index=\(index.map(String.init) ?? "nil") focus=\(focus ? 1 : 0) " +
            "elapsedMs=\(debugElapsedMs(since: attachStart))"
        )
#endif
        return detached.panelId
    }
    // MARK: - Focus Management

    /// A socket layout move has no focus intent. Keep the selected panel (and
    /// its area, unless that very panel moved), including delayed Bonsplit callbacks.
    /// Leave the normal drag delegate enabled so a sole-panel move repairs the
    /// placeholder left in its source area.
    func movePanelToSplitPreservingFocus(
        _ panelId: UUID,
        orientation: SplitOrientation,
        insertFirst: Bool
    ) -> PaneID? {
        guard let tabId = bonsplitTabIdFromTabId(panelId) else { return nil }
        let previousPaneId = bonsplitController.focusedPaneId
        let previousPanelId = focusedPanelId
        let previousHostedView = focusedTerminalPanel?.hostedView
        guard let newPaneId = movingTabIntoSplit(nil, orientation: orientation, tab: tabId, insertFirst: insertFirst) else {
            return nil
        }

        if previousPanelId == nil, let previousPaneId {
            bonsplitController.focusPane(previousPaneId)
        }
        preserveFocusAfterNonFocusSplit(
            preferredPanelId: previousPanelId,
            splitPanelId: panelId,
            previousHostedView: previousHostedView
        )
        return newPaneId
    }

    /// Shows `panelId` in its area; the operator's focus stays where it is.
    func showInArea(_ panelId: UUID) {
        guard let pane = paneId(forPanelId: panelId), let tab = bonsplitTabIdFromTabId(panelId),
              bonsplitController.selectedTab(inPane: pane)?.id != tab else { return }
        let previousFocusedPanelId = focusedPanelId
        let previousHostedView = focusedTerminalPanel?.hostedView
        bonsplitController.selectTab(tab)
        preserveFocusAfterNonFocusSplit(preferredPanelId: previousFocusedPanelId, splitPanelId: panelId,
                                        previousHostedView: previousHostedView)
    }

    private func preserveFocusAfterNonFocusSplit(
        preferredPanelId: UUID?,
        splitPanelId: UUID,
        previousHostedView: GhosttySurfaceScrollView?
    ) {
        guard let preferredPanelId, panels[preferredPanelId] != nil else {
            clearNonFocusSplitFocusReassert()
            scheduleFocusReconcile()
            return
        }

        let generation = beginNonFocusSplitFocusReassert(
            preferredPanelId: preferredPanelId,
            splitPanelId: splitPanelId
        )

        // Bonsplit splitPane focuses the newly created pane and may emit one delayed
        // didSelect/didFocus callback. Re-assert focus over multiple turns so model
        // focus and AppKit first responder stay aligned with non-focus-intent splits.
        reassertFocusAfterNonFocusSplit(
            generation: generation,
            preferredPanelId: preferredPanelId,
            splitPanelId: splitPanelId,
            previousHostedView: previousHostedView,
            allowPreviousHostedView: true
        )

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reassertFocusAfterNonFocusSplit(
                generation: generation,
                preferredPanelId: preferredPanelId,
                splitPanelId: splitPanelId,
                previousHostedView: previousHostedView,
                allowPreviousHostedView: false
            )

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reassertFocusAfterNonFocusSplit(
                    generation: generation,
                    preferredPanelId: preferredPanelId,
                    splitPanelId: splitPanelId,
                    previousHostedView: previousHostedView,
                    allowPreviousHostedView: false
                )
                self.scheduleFocusReconcile()
                self.clearNonFocusSplitFocusReassert(generation: generation)
            }
        }
    }

    private func reassertFocusAfterNonFocusSplit(
        generation: UInt64,
        preferredPanelId: UUID,
        splitPanelId: UUID,
        previousHostedView: GhosttySurfaceScrollView?,
        allowPreviousHostedView: Bool
    ) {
        guard matchesPendingNonFocusSplitFocusReassert(
            generation: generation,
            preferredPanelId: preferredPanelId,
            splitPanelId: splitPanelId
        ) else {
            return
        }

        guard panels[preferredPanelId] != nil else {
            clearNonFocusSplitFocusReassert(generation: generation)
            return
        }

        if focusedPanelId == splitPanelId {
            focusPanel(
                preferredPanelId,
                previousHostedView: allowPreviousHostedView ? previousHostedView : nil
            )
            return
        }

        guard focusedPanelId == preferredPanelId,
              let terminalPanel = terminalPanel(for: preferredPanelId) else {
            return
        }
        terminalPanel.hostedView.ensureFocus(for: id, surfaceId: preferredPanelId)
    }

    func focusPanel(
        _ panelId: UUID,
        previousHostedView: GhosttySurfaceScrollView? = nil,
        trigger: FocusPanelTrigger = .standard
    ) {
        markExplicitFocusIntent(on: panelId)
#if DEBUG
        let pane = bonsplitController.focusedPaneId?.id.uuidString.prefix(5) ?? "nil"
        let triggerLabel = trigger == .terminalFirstResponder ? "firstResponder" : "standard"
        dlog("focus.panel panel=\(panelId.uuidString.prefix(5)) pane=\(pane) trigger=\(triggerLabel)")
        FocusLogStore.shared.append(
            "Workspace.focusPanel panelId=\(panelId.uuidString) focusedPane=\(pane) trigger=\(triggerLabel)"
        )
#endif
        guard let bonsplitTabId = bonsplitTabIdFromTabId(panelId) else { return }
        let currentlyFocusedPanelId = focusedPanelId

        // Capture the currently focused terminal view so we can explicitly move AppKit first
        // responder when focusing another terminal (helps avoid "highlighted but typing goes to
        // another pane" after heavy split/tab mutations).
        // When a caller passes an explicit previousHostedView (e.g. during split creation where
        // bonsplit has already mutated focusedPaneId), prefer it over the derived value.
        let previousTerminalHostedView = previousHostedView ?? focusedTerminalPanel?.hostedView

        // `selectTab` does not necessarily move bonsplit's focused pane. For programmatic focus
        // (socket API, notification click, etc.), ensure the target tab's pane becomes focused
        // so `focusedPanelId` and follow-on focus logic are coherent.
        let targetPaneId = bonsplitController.allPaneIds.first(where: { paneId in
            bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == bonsplitTabId })
        })
        let selectionAlreadyConverged: Bool = {
            guard let targetPaneId else { return false }
            return bonsplitController.focusedPaneId == targetPaneId &&
                bonsplitController.selectedTab(inPane: targetPaneId)?.id == bonsplitTabId
        }()
        let shouldSuppressReentrantRefocus = trigger == .terminalFirstResponder && selectionAlreadyConverged
#if DEBUG
        let targetPaneShort = targetPaneId.map { String($0.id.uuidString.prefix(5)) } ?? "nil"
        let focusedPaneShort = bonsplitController.focusedPaneId.map { String($0.id.uuidString.prefix(5)) } ?? "nil"
        let selectedTabShort = bonsplitController.focusedPaneId
            .flatMap { bonsplitController.selectedTab(inPane: $0)?.id }
            .map { String($0.uuid.uuidString.prefix(5)) } ?? "nil"
        let currentPanelShort = currentlyFocusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        dlog(
            "focus.panel.begin workspace=\(id.uuidString.prefix(5)) " +
            "panel=\(panelId.uuidString.prefix(5)) trigger=\(String(describing: trigger)) " +
            "targetPane=\(targetPaneShort) focusedPane=\(focusedPaneShort) selectedTab=\(selectedTabShort) " +
            "converged=\(selectionAlreadyConverged ? 1 : 0) " +
            "currentPanel=\(currentPanelShort)"
        )
        if shouldSuppressReentrantRefocus {
            dlog(
                "focus.panel.skipReentrant panel=\(panelId.uuidString.prefix(5)) " +
                "reason=firstResponderAlreadyConverged"
            )
        }
#endif

        if let targetPaneId, !selectionAlreadyConverged {
#if DEBUG
            dlog(
                "focus.panel.focusPane workspace=\(id.uuidString.prefix(5)) " +
                "panel=\(panelId.uuidString.prefix(5)) pane=\(targetPaneId.id.uuidString.prefix(5))"
            )
#endif
            bonsplitController.focusPane(targetPaneId)
        }

        if !selectionAlreadyConverged {
#if DEBUG
            dlog(
                "focus.panel.selectTab workspace=\(id.uuidString.prefix(5)) " +
                "panel=\(panelId.uuidString.prefix(5)) tab=\(bonsplitTabId.uuid.uuidString.prefix(5))"
            )
#endif
            bonsplitController.selectTab(bonsplitTabId)
        }

        if let targetPaneId {
            let activationIntent = panels[panelId]?.preferredFocusIntentForActivation()
            applyPanelSelection(
                bonsplitTabId: bonsplitTabId,
                inPane: targetPaneId,
                reassertAppKitFocus: !shouldSuppressReentrantRefocus,
                focusIntent: activationIntent,
                previousTerminalHostedView: previousTerminalHostedView
            )
        }

        if let browserPanel = panels[panelId] as? BrowserPanel {
            maybeAutoFocusBrowserAddressBarOnPanelFocus(browserPanel, trigger: trigger)
        }

        if trigger == .terminalFirstResponder,
           panels[panelId] is TerminalPanel {
            beginEventDrivenLayoutFollowUp(
                reason: "workspace.focusPanel.terminal",
                terminalFocusPanelId: panelId
            )
        }
    }

    private func maybeAutoFocusBrowserAddressBarOnPanelFocus(
        _ browserPanel: BrowserPanel,
        trigger: FocusPanelTrigger
    ) {
        guard trigger == .standard else { return }
        guard !isCommandPaletteVisibleForWorkspaceWindow() else { return }
        guard !browserPanel.shouldSuppressOmnibarAutofocus() else { return }
        guard browserPanel.isShowingNewPanelPage || browserPanel.preferredURLStringForOmnibar() == nil else { return }

        _ = browserPanel.requestAddressBarFocus()
        NotificationCenter.default.post(name: .browserFocusAddressBar, object: browserPanel.id)
    }

    private func isCommandPaletteVisibleForWorkspaceWindow() -> Bool {
        guard let app = AppDelegate.shared else {
            return false
        }

        if let manager = app.workspaceManagerFor(workspaceId: id),
           let windowId = app.windowId(for: manager),
           let window = app.mainWindow(for: windowId),
           app.isCommandPaletteVisible(for: window) {
            return true
        }

        if let keyWindow = NSApp.keyWindow, app.isCommandPaletteVisible(for: keyWindow) {
            return true
        }
        if let mainWindow = NSApp.mainWindow, app.isCommandPaletteVisible(for: mainWindow) {
            return true
        }
        return false
    }

    func moveFocus(direction: NavigationDirection) {
        // Unfocus the currently-focused panel before navigating.
        if let prevPanelId = focusedPanelId, let prev = panels[prevPanelId] {
            prev.unfocus()
        }

        bonsplitController.navigateFocus(direction: direction)

        // Always reconcile selection/focus after navigation so AppKit first-responder and
        // bonsplit's focused pane stay aligned, even through split tree mutations.
        if let paneId = bonsplitController.focusedPaneId,
           let bonsplitTabId = bonsplitController.selectedTab(inPane: paneId)?.id {
            applyPanelSelection(bonsplitTabId: bonsplitTabId, inPane: paneId)
        }
        noteOperatorPanelSelection()
    }

    /// C11H-246: keyboard panel selection (next, previous, by number, last,
    /// by direction) is the operator naming the panel it lands on. A socket
    /// request driving the same methods is never an open (the store checks).
    func noteOperatorPanelSelection() {
        TerminalNotificationStore.shared.dismissFlagNotificationForOperatorOpen(workspaceId: id, surfaceId: focusedPanelId)
    }

    /// C11H-246: a pointer tab selection in the strip, the collapsed sheet or
    /// the rail, the tab already shown included.
    func noteOperatorTabSelection(bonsplitTabId: TabID) {
        guard let panelId = tabIdFromBonsplitTabId(bonsplitTabId) else { return }
        TerminalNotificationStore.shared.dismissFlagNotificationForOperatorOpen(workspaceId: id, surfaceId: panelId)
    }

    // MARK: - Surface Navigation

    /// Select the next surface in the currently focused pane
    func selectNextSurface() {
        bonsplitController.selectNextTab()

        if let paneId = bonsplitController.focusedPaneId,
           let bonsplitTabId = bonsplitController.selectedTab(inPane: paneId)?.id {
            applyPanelSelection(bonsplitTabId: bonsplitTabId, inPane: paneId)
        }
        noteOperatorPanelSelection()
    }

    /// Select the previous surface in the currently focused pane
    func selectPreviousSurface() {
        bonsplitController.selectPreviousTab()

        if let paneId = bonsplitController.focusedPaneId,
           let bonsplitTabId = bonsplitController.selectedTab(inPane: paneId)?.id {
            applyPanelSelection(bonsplitTabId: bonsplitTabId, inPane: paneId)
        }
        noteOperatorPanelSelection()
    }

    /// Select a surface by index in the currently focused pane
    func selectSurface(at index: Int) {
        guard let focusedPaneId = bonsplitController.focusedPaneId else { return }
        let bonsplitTabs = bonsplitController.tabs(inPane: focusedPaneId)
        guard index >= 0 && index < bonsplitTabs.count else { return }
        bonsplitController.selectTab(bonsplitTabs[index].id)

        if let bonsplitTabId = bonsplitController.selectedTab(inPane: focusedPaneId)?.id {
            applyPanelSelection(bonsplitTabId: bonsplitTabId, inPane: focusedPaneId)
        }
        noteOperatorPanelSelection()
    }

    /// Select the last surface in the currently focused pane
    func selectLastSurface() {
        guard let focusedPaneId = bonsplitController.focusedPaneId else { return }
        let bonsplitTabs = bonsplitController.tabs(inPane: focusedPaneId)
        guard let last = bonsplitTabs.last else { return }
        bonsplitController.selectTab(last.id)

        if let bonsplitTabId = bonsplitController.selectedTab(inPane: focusedPaneId)?.id {
            applyPanelSelection(bonsplitTabId: bonsplitTabId, inPane: focusedPaneId)
        }
        noteOperatorPanelSelection()
    }

    /// Create a new terminal surface in the currently focused pane
    @discardableResult
    func newTerminalSurfaceInFocusedPane(focus: Bool? = nil, machine: HCMachineRequest = .local) -> TerminalPanel? {
        guard let focusedPaneId = bonsplitController.focusedPaneId else { return nil }
        return newTerminalSurface(inPane: focusedPaneId, focus: focus, machine: machine)
    }

    @discardableResult
    func clearSplitZoom() -> Bool {
        bonsplitController.clearPaneZoom()
    }

    @discardableResult
    func toggleSplitZoom(panelId: UUID) -> Bool {
        let wasSplitZoomed = bonsplitController.isSplitZoomed
        guard let paneId = paneId(forPanelId: panelId) else { return false }
        guard bonsplitController.togglePaneZoom(inPane: paneId) else { return false }
        focusPanel(panelId)
        reconcileTerminalPortalVisibilityForCurrentRenderedLayout()
        reconcileBrowserPortalVisibilityForCurrentRenderedLayout(reason: "workspace.toggleSplitZoom")
        if let browserPanel = browserPanel(for: panelId) {
            browserPanel.preparePortalHostReplacementForNextDistinctClaim(
                inPane: paneId,
                reason: "workspace.toggleSplitZoom"
            )
        }
        beginEventDrivenLayoutFollowUp(
            reason: "workspace.toggleSplitZoom",
            browserPanelId: browserPanel(for: panelId) != nil ? panelId : nil,
            browserExitFocusPanelId: (wasSplitZoomed && !bonsplitController.isSplitZoomed) ? panelId : nil,
            includeGeometry: true
        )
        return true
    }

    // MARK: - Context Menu Shortcuts

    static func buildContextMenuShortcuts() -> [TabContextAction: KeyboardShortcut] {
        var shortcuts: [TabContextAction: KeyboardShortcut] = [:]
        let mappings: [(TabContextAction, KeyboardShortcutSettings.Action)] = [
            (.rename, .renamePanel),
            (.toggleZoom, .toggleSplitZoom),
            (.newTerminalToRight, .newSurface),
        ]
        for (contextAction, settingsAction) in mappings {
            let stored = KeyboardShortcutSettings.shortcut(for: settingsAction)
            if let key = stored.keyEquivalent {
                shortcuts[contextAction] = KeyboardShortcut(key, modifiers: stored.eventModifiers)
            }
        }
        // C11-26: ⌘W routes through AppDelegate's keyDown handler, not a
        // SwiftUI .keyboardShortcut on a Button. Surface the hint in the
        // context menu anyway so the gesture is discoverable. Hardcoded
        // because there's no KeyboardShortcutSettings.Action for it.
        shortcuts[.closeTab] = KeyboardShortcut("w", modifiers: .command)
        return shortcuts
    }

    /// Snapshot of the workspace tab color palette mapped into the Bonsplit
    /// menu shape. Built once at workspace init; the user-defaults-backed
    /// palette can grow during a session, but we accept the slight staleness
    /// here in exchange for not adding a defaults observer in slice 4. A
    /// follow-up can refresh this on UserDefaults change if needed.
    static func bonsplitTabColorPalette() -> [BonsplitTabColorMenuItem] {
        WorkspaceColorSettings.palette().map { entry in
            BonsplitTabColorMenuItem(
                id: entry.id,
                label: entry.name,
                hex: entry.hex
            )
        }
    }

    // MARK: - Flash/Notification Support

    /// CMUX-10: typed values for the `flash_state` surface-manifest key.
    /// The JSON wire format stays a plain string ("persistent"), so existing
    /// socket clients (CLI, Python e2e, agent polling) keep working unchanged.
    /// The enum exists only to narrow the in-process write/read sites so a
    /// future second state value cannot drift across call sites as a typo.
    enum FlashState: String {
        case persistent

        /// Manifest key under which the value is written. Centralized here so
        /// the start, cancel, and session-restore paths all reference the
        /// same constant instead of repeating the literal.
        static let metadataKey = "flash_state"
    }

    /// Single fan-out for a focus flash. Drives, in order:
    ///   (a) the targeted panel's pane-content flash (existing behavior),
    ///   (b) the Bonsplit tab strip — scrolls the matching tab into view and
    ///       plays a brief pulse on it (visual-only; selection is unchanged),
    ///   (c) the sidebar workspace row — gentle accent pulse so the operator
    ///       can locate the workspace at a glance even when viewing another.
    /// Gated on `NotificationPaneFlashSettings` so disabling the user-facing
    /// "Pane Flash" toggle silences all three channels consistently.
    func triggerFocusFlash(panelId: UUID) {
        triggerFocusFlash(panelId: panelId, appearance: FlashAppearance.current(envelope: .paneRing))
    }

    /// CMUX-10: variant that threads a per-call appearance (color override
    /// from the CLI / socket) through to the pane and sidebar render paths.
    /// Bonsplit's `flashTab` does not accept a color callback, so the tab-
    /// strip pulse stays on the bonsplit-internal accent and is intentionally
    /// not retinted here.
    @discardableResult
    func triggerFocusFlash(
        panelId: UUID,
        appearance: FlashAppearance,
        persistent: Bool = false,
        source: String = "focus",
        requestedAt: FlashRequestTime = FlashRequestTime()
    ) -> FocusFlashRequest? {
        guard NotificationAreaFlashSettings.isEnabled() else { return nil }

        // CMUX-10: persistent on the focused surface in the focused window
        // degrades to a one-shot. Persistence is "look at this when you
        // eventually look back" — meaningless when the operator is already
        // looking. The color override is still honored.
        if persistent && isFocusedTargetForPersistentFlash(panelId: panelId) {
            return runFlashPulse(panelId: panelId, appearance: appearance, source: source, requestedAt: requestedAt)
        }

        let request = runFlashPulse(panelId: panelId, appearance: appearance, source: source, requestedAt: requestedAt)

        guard persistent else { return request }

        // Replace any existing timer for this panel before installing a new one,
        // so back-to-back persistent triggers don't leak timers.
        if let existing = persistentFlashPanels[panelId] {
            existing.timer.invalidate()
        }

        let interval = appearance.envelope.duration + 0.6
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                guard var state = self.persistentFlashPanels[panelId] else { return }
                let now = Date()
                let lastEmittedAt = state.lastBreadcrumbAt ?? state.startedAt
                if state.lastBreadcrumbAt == nil || now.timeIntervalSince(lastEmittedAt) >= 60 {
                    sentryBreadcrumb("flash.persistent.tick", category: "flash", data: [
                        "panelId": panelId.uuidString,
                        "seconds_active": Int(now.timeIntervalSince(state.startedAt)),
                        "seconds_since_last_tick_breadcrumb": Int(now.timeIntervalSince(lastEmittedAt)),
                        "app_active": NSApp?.isActive ?? false
                    ])
                    state.lastBreadcrumbAt = now
                    self.persistentFlashPanels[panelId] = state
                }
                self.runFlashPulse(panelId: panelId, appearance: appearance, source: "persistent", recordsEvents: false)
            }
        }
        persistentFlashPanels[panelId] = PersistentFlashState(
            appearance: appearance,
            timer: timer,
            startedAt: Date(),
            lastBreadcrumbAt: nil
        )

        // Manifest overlay: write once on start so external agents asking
        // "is this surface still calling for attention?" can find out via
        // get-metadata without subscribing to per-frame state. Failure is
        // non-fatal (the timer still drives the visual pulse) but the
        // manifest contract is briefly out of sync, so log instead of
        // silently swallowing.
        do {
            try PanelMetadataStore.shared.setMetadata(
                workspaceId: id,
                surfaceId: panelId,
                partial: [FlashState.metadataKey: FlashState.persistent.rawValue],
                mode: .merge,
                source: .declare
            )
        } catch {
#if DEBUG
            dlog("flash.manifest.set workspace=\(id.uuidString.prefix(8)) panel=\(panelId.uuidString.prefix(8)) error=\(error)")
#endif
        }
        return request
    }

    /// CMUX-10: clear a persistent flash on a single panel. Idempotent —
    /// safe to call from click-to-dismiss handlers without checking state.
    func cancelPersistentFlash(panelId: UUID) {
        guard let state = persistentFlashPanels.removeValue(forKey: panelId) else { return }
        state.timer.invalidate()
        do {
            try PanelMetadataStore.shared.clearMetadata(
                workspaceId: id,
                surfaceId: panelId,
                keys: [FlashState.metadataKey],
                source: .declare
            )
        } catch {
#if DEBUG
            dlog("flash.manifest.clear workspace=\(id.uuidString.prefix(8)) panel=\(panelId.uuidString.prefix(8)) error=\(error)")
#endif
        }
    }

    /// CMUX-10: clear all persistent flashes on this workspace. Used by the
    /// sidebar-row tap-to-dismiss path so clicking a workspace clears any
    /// pending persistent flashes inside it.
    func cancelAllPersistentFlashes() {
        guard !persistentFlashPanels.isEmpty else { return }
        let panelIds = Array(persistentFlashPanels.keys)
        for panelId in panelIds {
            cancelPersistentFlash(panelId: panelId)
        }
    }

    /// CMUX-10: shared fan-out used by both one-shot and persistent flash
    /// pulses. Stays small to keep pulse-firing predictable; lifecycle and
    /// timer management live in `triggerFocusFlash` / `cancelPersistentFlash`.
    @discardableResult
    private func runFlashPulse(
        panelId: UUID,
        appearance: FlashAppearance,
        source: String,
        requestedAt: FlashRequestTime = FlashRequestTime(),
        recordsEvents: Bool = true
    ) -> FocusFlashRequest {
        let request = FocusFlashRequest(
            workspaceId: id, panelId: panelId, time: requestedAt, source: source,
            appearance: appearance, duration: appearance.envelope.duration, recordsEvents: recordsEvents
        )
        EventEmitter.shared.emitFlashRequested(request)
        panels[panelId]?.triggerFlash(appearance: appearance)
        if let bonsplitTabId = bonsplitTabIdFromTabId(panelId) {
            bonsplitController.flashTab(bonsplitTabId)
        }
        sidebarFlashRequest = request
        return request
    }

    /// CMUX-10: true when a persistent-flash request would target the panel
    /// the operator is already looking at — i.e. this workspace is selected,
    /// the panel is the focused panel, and the focused window owns the app.
    /// Used to degrade `--persistent` to a one-shot pulse in that case.
    private func isFocusedTargetForPersistentFlash(panelId: UUID) -> Bool {
        guard let workspaceManager = AppDelegate.shared?.workspaceManager else { return false }
        guard workspaceManager.selectedWorkspaceId == self.id else { return false }
        guard self.focusedPanelId == panelId else { return false }
        guard NSApp.isActive else { return false }
        return true
    }

    func triggerNotificationFocusFlash(
        panelId: UUID,
        requiresSplit: Bool = false,
        shouldFocus: Bool = true
    ) {
        guard terminalPanel(for: panelId) != nil else { return }
        if shouldFocus {
            focusPanel(panelId)
        }
        let isSplit = bonsplitController.allPaneIds.count > 1 || panels.count > 1
        if requiresSplit && !isSplit {
            return
        }
        triggerFocusFlash(panelId: panelId)
    }

    func triggerDebugFlash(panelId: UUID) {
        triggerNotificationFocusFlash(panelId: panelId, requiresSplit: false, shouldFocus: true)
    }

    // MARK: - Portal Lifecycle

    /// Hide all terminal portal views for this workspace.
    /// Called before the workspace is unmounted to prevent portal-hosted terminal
    /// views from covering browser panes in the newly selected workspace.
    func hideAllTerminalPortalViews() {
        for panel in panels.values {
            guard let terminal = panel as? TerminalPanel else { continue }
            terminal.hostedView.setVisibleInUI(false)
            TerminalWindowPortalRegistry.hideHostedView(terminal.hostedView)
        }
    }

    func hideAllBrowserPortalViews() {
        for panel in panels.values {
            guard let browser = panel as? BrowserPanel else { continue }
            browser.hideBrowserPortalView(source: "workspaceRetire")
        }
    }

    // MARK: - Utility

    /// Create a new terminal panel (used when replacing the last panel)
    @discardableResult
    func createReplacementTerminalPanel() -> TerminalPanel {
        let workingDirectory = newSurfaceWorkingDirectory(explicit: nil, sourcePanelId: focusedPanelId).path
        let inheritedConfig = inheritedTerminalConfig(
            preferredPanelId: focusedPanelId,
            inPane: bonsplitController.focusedPaneId
        )
        let newPanel = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_TAB,
            configTemplate: inheritedConfig,
            workingDirectory: workingDirectory
        )
        panels[newPanel.id] = newPanel
        panelTitles[newPanel.id] = newPanel.displayTitle
        seedTerminalInheritanceFontPoints(panelId: newPanel.id, configTemplate: inheritedConfig)

        // Create tab in bonsplit
        if let newBonsplitTabId = bonsplitController.createTab(
            title: TitleFormatting.sidebarLabel(from: newPanel.displayTitle),
            icon: newPanel.displayIcon,
            kind: PanelKind.terminal,
            isDirty: newPanel.isDirty,
            isPinned: false,
            displayOrdinal: TerminalController.shared.surfaceOrdinal(forSurfaceUUID: newPanel.id)
        ) {
            bonsplitTabIdToTabId[newBonsplitTabId] = newPanel.id
        }

        return newPanel
    }

    /// Whether closing this whole workspace asks first. Only a lone idle
    /// terminal closes without asking; a pinned workspace, several surfaces,
    /// a browser or markdown surface, or anything running all ask, because
    /// a closed workspace cannot be reopened.
    func needsConfirmCloseWorkspace() -> Bool {
        if isPinned { return true }
        guard panels.count == 1, panels.values.first is TerminalPanel else { return true }
        return needsConfirmClose()
    }

    /// Check if any panel needs close confirmation
    func needsConfirmClose() -> Bool {
        for (panelId, panel) in panels {
            if let terminalPanel = panel as? TerminalPanel,
               panelNeedsConfirmClose(panelId: panelId, fallbackNeedsConfirmClose: terminalPanel.needsConfirmClose()) {
                return true
            }
        }
        return false
    }

    private func reconcileFocusState() {
        guard isSelectedInOwningWindowForReconciliation, !isReconcilingFocusState else { return }
        isReconcilingFocusState = true
        defer { isReconcilingFocusState = false }

        // Source of truth: bonsplit focused pane + selected tab.
        // AppKit first responder must converge to this model state, not the other way around.
        var targetPanelId: UUID?

        if let focusedPane = bonsplitController.focusedPaneId,
           let focusedBonsplitTab = bonsplitController.selectedTab(inPane: focusedPane),
           let mappedPanelId = tabIdFromBonsplitTabId(focusedBonsplitTab.id),
           panels[mappedPanelId] != nil {
            targetPanelId = mappedPanelId
        } else {
            for pane in bonsplitController.allPaneIds {
                guard let selectedBonsplitTab = bonsplitController.selectedTab(inPane: pane),
                      let mappedPanelId = tabIdFromBonsplitTabId(selectedBonsplitTab.id),
                      panels[mappedPanelId] != nil else { continue }
                bonsplitController.focusPane(pane)
                bonsplitController.selectTab(selectedBonsplitTab.id)
                targetPanelId = mappedPanelId
                break
            }
        }

        if targetPanelId == nil, let fallbackPanelId = panels.keys.first {
            targetPanelId = fallbackPanelId
            if let fallbackBonsplitTabId = bonsplitTabIdFromTabId(fallbackPanelId),
               let fallbackPane = bonsplitController.allPaneIds.first(where: { paneId in
                   bonsplitController.tabs(inPane: paneId).contains(where: { $0.id == fallbackBonsplitTabId })
               }) {
                bonsplitController.focusPane(fallbackPane)
                bonsplitController.selectTab(fallbackBonsplitTabId)
            }
        }

        guard let targetPanelId, let targetPanel = panels[targetPanelId] else { return }

        for (panelId, panel) in panels where panelId != targetPanelId {
            panel.unfocus()
        }

        targetPanel.focus()
        if let terminalPanel = targetPanel as? TerminalPanel {
            terminalPanel.hostedView.ensureFocus(for: id, surfaceId: targetPanelId)
        }
        if let dir = panelDirectories[targetPanelId] {
            currentDirectory = dir
            noteCurrentDirectorySource(panelId: targetPanelId)
        }
        gitBranch = panelGitBranches[targetPanelId]
        pullRequest = panelPullRequests[targetPanelId]
    }

    /// Reconcile focus/first-responder convergence.
    /// Coalesce to the next main-queue turn so bonsplit selection/pane mutations settle first.
    private func scheduleFocusReconcile() {
#if DEBUG
        if isDetachingCloseTransaction {
            debugFocusReconcileScheduledDuringDetachCount += 1
        }
#endif
        guard !focusReconcileScheduled else { return }
        focusReconcileScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.focusReconcileScheduled = false
            self.reconcileFocusState()
        }
    }

    private func beginEventDrivenLayoutFollowUp(
        reason: String,
        browserPanelId: UUID? = nil,
        browserExitFocusPanelId: UUID? = nil,
        terminalFocusPanelId: UUID? = nil,
        includeGeometry: Bool = false,
        timeout: TimeInterval = Workspace.defaultLayoutFollowUpTimeout
    ) {
        layoutFollowUpReason = reason
        if let browserPanelId {
            layoutFollowUpBrowserPanelId = browserPanelId
        }
        if let browserExitFocusPanelId {
            layoutFollowUpBrowserExitFocusPanelId = browserExitFocusPanelId
        }
        if let terminalFocusPanelId {
            layoutFollowUpTerminalFocusPanelId = terminalFocusPanelId
        }
        layoutFollowUpNeedsGeometryPass = layoutFollowUpNeedsGeometryPass || includeGeometry
        layoutFollowUpStalledAttemptCount = 0
        // Invalidate any pending retry whose delay was computed from a stale stall count.
        // Incrementing the version causes old closures to exit early; clearing the flag
        // allows scheduleLayoutFollowUpAttempt() below to enqueue a fresh asyncAfter(0).
        layoutFollowUpAttemptVersion &+= 1
        layoutFollowUpAttemptScheduled = false

        if layoutFollowUpTimeoutWorkItem == nil {
            installLayoutFollowUpObservers()
        }
        refreshLayoutFollowUpTimeout(after: timeout)
        // Defer the full-window layout flush until the current layout pass unwinds.
        // Structural callers can arrive from SwiftUI geometry updates, where a
        // synchronous displayIfNeeded() re-enters AppKit layout.
        scheduleLayoutFollowUpAttempt()
    }

    private func installLayoutFollowUpObservers() {
        guard layoutFollowUpTimeoutWorkItem == nil else { return }

        let enqueueAttempt: () -> Void = { [weak self] in
            self?.wakeLayoutFollowUpForStructuralEvent()
        }

        // Do not observe NSWindow.didUpdateNotification: AppKit posts it on
        // every tracking tick (including terminal scroll), which previously
        // pumped the all-window flush for each tick. Structural observers below
        // plus the bounded retry loop provide convergence without that firehose.
        layoutFollowUpObservers.append(NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: nil,
            queue: .main
        ) { _ in
            enqueueAttempt()
        })
        layoutFollowUpObservers.append(NotificationCenter.default.addObserver(
            forName: .terminalSurfaceHostedViewDidMoveToWindow,
            object: nil,
            queue: .main
        ) { _ in
            enqueueAttempt()
        })
        layoutFollowUpObservers.append(NotificationCenter.default.addObserver(
            forName: .terminalPortalVisibilityDidChange,
            object: nil,
            queue: .main
        ) { _ in
            enqueueAttempt()
        })
        layoutFollowUpObservers.append(NotificationCenter.default.addObserver(
            forName: .browserPortalRegistryDidChange,
            object: nil,
            queue: .main
        ) { _ in
            enqueueAttempt()
        })
        layoutFollowUpObservers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidBecomeFirstResponderSurface,
            object: nil,
            queue: .main
        ) { _ in
            enqueueAttempt()
        })
        layoutFollowUpObservers.append(NotificationCenter.default.addObserver(
            forName: .browserDidBecomeFirstResponderWebView,
            object: nil,
            queue: .main
        ) { _ in
            enqueueAttempt()
        })
        layoutFollowUpPanelsCancellable = $panels
            .map { _ in () }
            .sink { _ in
                enqueueAttempt()
            }
    }

    private func refreshLayoutFollowUpTimeout(after timeout: TimeInterval) {
        layoutFollowUpTimeoutWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.clearLayoutFollowUp()
        }
        layoutFollowUpTimeoutWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: workItem)
    }

    private func clearLayoutFollowUp() {
        layoutFollowUpTimeoutWorkItem?.cancel()
        layoutFollowUpTimeoutWorkItem = nil
        layoutFollowUpObservers.forEach { NotificationCenter.default.removeObserver($0) }
        layoutFollowUpObservers.removeAll()
        layoutFollowUpPanelsCancellable?.cancel()
        layoutFollowUpPanelsCancellable = nil
        layoutFollowUpReason = nil
        layoutFollowUpTerminalFocusPanelId = nil
        layoutFollowUpBrowserPanelId = nil
        layoutFollowUpBrowserExitFocusPanelId = nil
        layoutFollowUpNeedsGeometryPass = false
        layoutFollowUpAttemptVersion &+= 1
        layoutFollowUpAttemptScheduled = false
        layoutFollowUpStalledAttemptCount = 0
    }

    /// Structural events are edge-triggered, so reset a pending stall backoff
    /// and run the next attempt promptly instead of letting the old delayed
    /// closure hold the follow-up open near its timeout.
    private func wakeLayoutFollowUpForStructuralEvent() {
        guard layoutFollowUpTimeoutWorkItem != nil else { return }
        layoutFollowUpStalledAttemptCount = 0
        layoutFollowUpAttemptVersion &+= 1
        layoutFollowUpAttemptScheduled = false
        scheduleLayoutFollowUpAttempt()
    }

    private func scheduleLayoutFollowUpAttempt() {
        guard layoutFollowUpTimeoutWorkItem != nil else { return }
        guard !layoutFollowUpAttemptScheduled else { return }

        layoutFollowUpAttemptScheduled = true
        let delay = layoutFollowUpBackoffDelay()
        let version = layoutFollowUpAttemptVersion
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            guard self.layoutFollowUpAttemptVersion == version else { return }
            self.layoutFollowUpAttemptScheduled = false
            self.attemptEventDrivenLayoutFollowUp()
        }
    }

    private func layoutFollowUpBackoffDelay() -> TimeInterval {
        guard layoutFollowUpStalledAttemptCount > 0 else { return 0 }
        let baseDelay: TimeInterval = 0.01
        let exponent = min(layoutFollowUpStalledAttemptCount - 1, 5)
        return min(0.25, baseDelay * pow(2.0, Double(exponent)))
    }

    private func flushWorkspaceWindowLayouts() {
#if DEBUG
        let flushStart = CACurrentMediaTime()
        debugLayoutFlushCount &+= 1
        let flushCount = debugLayoutFlushCount
        let flushReason = layoutFollowUpReason ?? "nil"
        let windowCount = NSApp.windows.count
        // Measure at the actual flush boundary, including attempts that return
        // immediately after convergence. Attempt-only logs miss those flushes.
        defer {
            let flushMs = (CACurrentMediaTime() - flushStart) * 1000
            dlog(
                "ws.layoutFollowUp.flush workspace=\(id.uuidString) " +
                "count=\(flushCount) windows=\(windowCount) " +
                "flushMs=\(String(format: "%.3f", flushMs)) reason=\(flushReason)"
            )
        }
#endif
        for window in NSApp.windows {
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()
        }
    }

    private func browserPortalAnchorReady(for browserPanel: BrowserPanel) -> Bool {
        let anchorView = browserPanel.portalAnchorView
        return
            anchorView.window != nil &&
            anchorView.superview != nil &&
            anchorView.bounds.width > 1 &&
            anchorView.bounds.height > 1
    }

    private func browserPortalReady(for browserPanel: BrowserPanel) -> Bool {
        browserPortalAnchorReady(for: browserPanel) &&
            browserPanel.webView.window != nil &&
            browserPanel.webView.superview != nil &&
            BrowserWindowPortalRegistry.isWebView(browserPanel.webView, boundTo: browserPanel.portalAnchorView)
    }

    private func browserSplitZoomExitFocusNeedsFollowUp(panelId: UUID) -> Bool {
        guard let browserPanel = browserPanel(for: panelId),
              let paneId = paneId(forPanelId: panelId),
              let bonsplitTabId = bonsplitTabIdFromTabId(panelId) else {
            return false
        }
        let selectionConverged =
            bonsplitController.focusedPaneId == paneId &&
            bonsplitController.selectedTab(inPane: paneId)?.id == bonsplitTabId
        return !selectionConverged || !browserPortalAnchorReady(for: browserPanel)
    }

    private func terminalFocusNeedsFollowUp() -> Bool {
        guard let panelId = layoutFollowUpTerminalFocusPanelId,
              let terminalPanel = terminalPanel(for: panelId) else {
            return false
        }
        return focusedPanelId != panelId || !terminalPanel.hostedView.isSurfaceViewFirstResponder()
    }

    private func browserPanelNeedsFollowUp() -> Bool {
        guard let panelId = layoutFollowUpBrowserPanelId,
              let browserPanel = browserPanel(for: panelId) else {
            return false
        }
        return !browserPortalReady(for: browserPanel)
    }

    private func attemptEventDrivenLayoutFollowUp() {
        guard layoutFollowUpTimeoutWorkItem != nil, !isAttemptingLayoutFollowUp else { return }
        isAttemptingLayoutFollowUp = true
        defer { isAttemptingLayoutFollowUp = false }
#if DEBUG
        let attemptStart = CACurrentMediaTime()
#endif

        flushWorkspaceWindowLayouts()
#if DEBUG
        let postFlushMs = (CACurrentMediaTime() - attemptStart) * 1000
#endif

        // A queued layout pass can outlive workspace selection. Keep background
        // geometry/startup work, but discard its obsolete first-responder intent.
        if !isSelectedInOwningWindowForReconciliation {
            layoutFollowUpTerminalFocusPanelId = nil
            layoutFollowUpBrowserExitFocusPanelId = nil
        }

        let geometryPendingBefore = layoutFollowUpNeedsGeometryPass
        let terminalPortalPendingBefore = terminalPortalVisibilityNeedsFollowUp()
        let browserVisibilityPendingBefore = browserPortalVisibilityNeedsFollowUp()
        let terminalFocusPendingBefore = terminalFocusNeedsFollowUp()
        let browserPanelPendingBefore = browserPanelNeedsFollowUp()
        let browserExitPendingBefore = layoutFollowUpBrowserExitFocusPanelId != nil

        if layoutFollowUpNeedsGeometryPass {
            layoutFollowUpNeedsGeometryPass = reconcileTerminalGeometryPass()
        }

        if let terminalFocusPanelId = layoutFollowUpTerminalFocusPanelId {
            if let terminalPanel = terminalPanel(for: terminalFocusPanelId),
               focusedPanelId == terminalFocusPanelId {
                terminalPanel.hostedView.ensureFocus(for: id, surfaceId: terminalFocusPanelId)
                if terminalPanel.hostedView.isSurfaceViewFirstResponder() {
                    layoutFollowUpTerminalFocusPanelId = nil
                }
            } else if terminalPanel(for: terminalFocusPanelId) == nil {
                layoutFollowUpTerminalFocusPanelId = nil
            }
        }

        reconcileTerminalPortalVisibilityForCurrentRenderedLayout()
        let terminalPortalPending = terminalPortalVisibilityNeedsFollowUp()

        let reason = layoutFollowUpReason ?? "workspace.layout"
        reconcileBrowserPortalVisibilityForCurrentRenderedLayout(reason: reason)
        let browserVisibilityPending = browserPortalVisibilityNeedsFollowUp()

        if let browserPanelId = layoutFollowUpBrowserPanelId {
            if let browserPanel = browserPanel(for: browserPanelId) {
                let anchorReady = browserPortalAnchorReady(for: browserPanel)
                let wasReady = browserPortalReady(for: browserPanel)
                if anchorReady && !wasReady {
                    BrowserWindowPortalRegistry.synchronizeForAnchor(browserPanel.portalAnchorView)
                }
                let isReady = browserPortalReady(for: browserPanel)
                if isReady,
                   (!wasReady || BrowserWindowPortalRegistry.debugSnapshot(for: browserPanel.webView)?.containerHidden == true) {
                    BrowserWindowPortalRegistry.refresh(
                        webView: browserPanel.webView,
                        reason: reason
                    )
                }
                if isReady {
                    layoutFollowUpBrowserPanelId = nil
                }
            } else {
                layoutFollowUpBrowserPanelId = nil
            }
        }

        if let browserExitFocusPanelId = layoutFollowUpBrowserExitFocusPanelId {
            if browserSplitZoomExitFocusNeedsFollowUp(panelId: browserExitFocusPanelId) {
                if browserPanel(for: browserExitFocusPanelId) != nil {
                    focusPanel(browserExitFocusPanelId)
                    scheduleFocusReconcile()
                } else {
                    layoutFollowUpBrowserExitFocusPanelId = nil
                }
            } else {
                layoutFollowUpBrowserExitFocusPanelId = nil
            }
        }

        let terminalFocusPending = terminalFocusNeedsFollowUp()
        let browserPanelPending = browserPanelNeedsFollowUp()
        let browserExitPending = layoutFollowUpBrowserExitFocusPanelId != nil
        let needsMoreWork =
            layoutFollowUpNeedsGeometryPass ||
            terminalPortalPending ||
            browserVisibilityPending ||
            terminalFocusPending ||
            browserPanelPending ||
            browserExitPending

        if !needsMoreWork {
            clearLayoutFollowUp()
            return
        }

        let didMakeProgress =
            (geometryPendingBefore && !layoutFollowUpNeedsGeometryPass) ||
            (terminalPortalPendingBefore && !terminalPortalPending) ||
            (browserVisibilityPendingBefore && !browserVisibilityPending) ||
            (terminalFocusPendingBefore && !terminalFocusPending) ||
            (browserPanelPendingBefore && !browserPanelPending) ||
            (browserExitPendingBefore && !browserExitPending)

        if didMakeProgress {
            layoutFollowUpStalledAttemptCount = 0
        } else {
            layoutFollowUpStalledAttemptCount += 1
        }
        // Keep retrying while work remains, including on stall. The delay is
        // exponentially backed off to 250 ms and bounded by the two-second
        // follow-up timeout. Structural events preempt that backoff above.
        scheduleLayoutFollowUpAttempt()
#if DEBUG
        let totalMs = (CACurrentMediaTime() - attemptStart) * 1000
        dlog(
            "ws.layoutFollowUp.attempt workspace=\(id.uuidString.prefix(5)) " +
            "totalMs=\(String(format: "%.2f", totalMs)) " +
            "flushMs=\(String(format: "%.2f", postFlushMs)) " +
            "didMakeProgress=\(didMakeProgress ? 1 : 0) needsMoreWork=\(needsMoreWork ? 1 : 0) " +
            "stalled=\(layoutFollowUpStalledAttemptCount) reason=\(layoutFollowUpReason ?? "nil")"
        )
#endif
    }

    /// Reconcile remaining terminal view geometries after split topology changes.
    /// This keeps AppKit bounds and Ghostty surface sizes in sync in the next runloop turn.
    private func reconcileTerminalGeometryPass() -> Bool {
        var needsFollowUpPass = false
#if DEBUG
        let passStart = CACurrentMediaTime()
        var refreshedCount = 0
        var skippedCount = 0
#endif

        // `attemptEventDrivenLayoutFollowUp` already flushes all window layouts via
        // `flushWorkspaceWindowLayouts()` before invoking this pass, so we do not re-flush
        // here. Phase 3 — removing the duplicate `layoutSubtreeIfNeeded` loop saves a
        // full-window layout pass on every reconcile attempt.

        for panel in panels.values {
            guard let terminalPanel = panel as? TerminalPanel else { continue }
            let hostedView = terminalPanel.hostedView
            let hasUsableBounds = hostedView.bounds.width > 1 && hostedView.bounds.height > 1
            let hasSurface = terminalPanel.surface.surface != nil
            let isAttached = terminalPanel.surface.isViewInWindow && hostedView.superview != nil

            // Split close/reparent churn can transiently detach a surviving terminal view.
            // Force one SwiftUI representable update so the portal binding reattaches it.
            if !isAttached || !hasUsableBounds || !hasSurface {
                terminalPanel.requestViewReattach()
                needsFollowUpPass = true
            }

            hostedView.reconcileGeometryNow()
            // Re-check surface after reconcileGeometryNow() which can trigger AppKit
            // layout and view lifecycle changes that free surfaces (#432).
            //
            // Phase 3 — only refresh when the surface is actually attachable. The
            // `forceRefresh()` body already early-returns on detached / zero-bounds
            // views, but skipping the call entirely avoids the per-panel dlog
            // emission and the entry into the Ghostty C bridge during the cascade
            // of follow-up passes that fire on every workspace switch.
            if terminalPanel.surface.surface != nil, isAttached, hasUsableBounds {
                terminalPanel.surface.forceRefresh()
#if DEBUG
                refreshedCount += 1
#endif
            } else {
#if DEBUG
                skippedCount += 1
#endif
            }
            if terminalPanel.surface.surface == nil, isAttached && hasUsableBounds {
                terminalPanel.surface.requestBackgroundSurfaceStartIfNeeded()
                needsFollowUpPass = true
            }
        }
#if DEBUG
        let passMs = (CACurrentMediaTime() - passStart) * 1000
        dlog(
            "ws.geometryReconcile.pass workspace=\(id.uuidString.prefix(5)) " +
            "ms=\(String(format: "%.2f", passMs)) refreshed=\(refreshedCount) skipped=\(skippedCount) " +
            "needsFollowUp=\(needsFollowUpPass ? 1 : 0)"
        )
#endif

        return needsFollowUpPass
    }

    /// C11H-207: a panel dragged out of this workspace into another window
    /// leaves this window in the background while its split tree collapses.
    /// SwiftUI can dismantle a surviving terminal's host there and send no
    /// further update, so its portal entry stays unbound (the terminal draws at
    /// its old frame) until something else touches the window. Once the
    /// collapse settles, ask each surviving terminal for one representable
    /// update (it rebinds a missing entry), then reconcile geometry.
    func reattachTerminalsAfterExternalRemoval() {
        for delay in [0.35, 1.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                for panel in self.panels.values {
                    (panel as? TerminalPanel)?.requestViewReattach()
                }
                self.scheduleTerminalGeometryReconcile()
            }
        }
    }

    private func scheduleTerminalGeometryReconcile() {
        beginEventDrivenLayoutFollowUp(
            reason: "workspace.geometry",
            includeGeometry: true
        )
    }

    private var isSelectedInOwningWindowForReconciliation: Bool {
        // The active app manager may belong to a different window. Resolve this
        // workspace's owner, including registered-window fallback during moves.
        guard let manager = owningWorkspaceManager ?? AppDelegate.shared?.workspaceManagerFor(workspaceId: id) else {
            return false
        }
        return manager.selectedWorkspaceId == id
    }

#if DEBUG
    var debugLayoutFollowUpSnapshotForTesting: (flushCount: UInt64, active: Bool) {
        (debugLayoutFlushCount, layoutFollowUpTimeoutWorkItem != nil)
    }

    func debugBeginDeferredLayoutFollowUpForTesting(
        includeGeometry: Bool = false,
        timeout: TimeInterval = Workspace.defaultLayoutFollowUpTimeout
    ) {
        beginEventDrivenLayoutFollowUp(
            reason: "test.deferred.layout",
            includeGeometry: includeGeometry,
            timeout: timeout
        )
    }

    func debugClearLayoutFollowUpForTesting() {
        clearLayoutFollowUp()
    }

    func debugRunLayoutFollowUpForTesting(terminalFocusPanelId: UUID? = nil) {
        beginEventDrivenLayoutFollowUp(
            reason: "test.workspace.layout",
            terminalFocusPanelId: terminalFocusPanelId
        )
        // Production callers observe the deferred attempt on the next run-loop
        // turn. This DEBUG-only seam intentionally drains one attempt directly
        // so its synchronous focus/visibility assertions keep their existing
        // contract without making the production begin path re-entrant again.
        layoutFollowUpAttemptVersion &+= 1
        layoutFollowUpAttemptScheduled = false
        attemptEventDrivenLayoutFollowUp()
        reconcileFocusState()
    }
#endif

    private func renderedVisiblePanelIdsForCurrentLayout() -> Set<UUID> {
        // Bonsplit retains a selected tab in every hidden workspace. Those tabs
        // are not visible UI and must not be reactivated by delayed layout work.
        guard isSelectedInOwningWindowForReconciliation else { return [] }
        let renderedPaneIds = bonsplitController.zoomedPaneId.map { [$0] } ?? bonsplitController.allPaneIds
        var visiblePanelIds: Set<UUID> = []

        for paneId in renderedPaneIds {
            let selectedBonsplitTab = bonsplitController.selectedTab(inPane: paneId) ?? bonsplitController.tabs(inPane: paneId).first
            guard let selectedBonsplitTab,
                  let panelId = tabIdFromBonsplitTabId(selectedBonsplitTab.id),
                  panels[panelId] != nil else {
                continue
            }
            visiblePanelIds.insert(panelId)
        }

        if let focusedPanelId,
           panels[focusedPanelId] != nil,
           let focusedPaneId = paneId(forPanelId: focusedPanelId),
           renderedPaneIds.contains(where: { $0.id == focusedPaneId.id }) {
            visiblePanelIds.insert(focusedPanelId)
        }

        return visiblePanelIds
    }

    @discardableResult
    private func reconcileTerminalPortalVisibilityForCurrentRenderedLayout() -> Bool {
        let visiblePanelIds = renderedVisiblePanelIdsForCurrentLayout()
        var didChange = false

        for panel in panels.values {
            guard let terminalPanel = panel as? TerminalPanel else { continue }
            let shouldBeVisible = visiblePanelIds.contains(terminalPanel.id)
            if terminalPanel.hostedView.debugPortalVisibleInUI != shouldBeVisible {
                terminalPanel.hostedView.setVisibleInUI(shouldBeVisible)
                didChange = true
            }
            let shouldBeActive = shouldBeVisible && focusedPanelId == terminalPanel.id
            if terminalPanel.hostedView.debugPortalActive != shouldBeActive {
                terminalPanel.hostedView.setActive(shouldBeActive)
                didChange = true
            }
            TerminalWindowPortalRegistry.updateEntryVisibility(
                for: terminalPanel.hostedView,
                visibleInUI: shouldBeVisible
            )
        }

        return didChange
    }

    private func terminalPortalVisibilityNeedsFollowUp() -> Bool {
        let visiblePanelIds = renderedVisiblePanelIdsForCurrentLayout()

        for panel in panels.values {
            guard let terminalPanel = panel as? TerminalPanel else { continue }
            let shouldBeVisible = visiblePanelIds.contains(terminalPanel.id)
            let hostedView = terminalPanel.hostedView

            if shouldBeVisible {
                if hostedView.isHidden || !terminalPanel.surface.isViewInWindow || hostedView.superview == nil {
                    return true
                }
            } else if !hostedView.isHidden {
                return true
            }
        }

        return false
    }

    @discardableResult
    private func reconcileBrowserPortalVisibilityForCurrentRenderedLayout(reason: String) -> Bool {
        let visiblePanelIds = renderedVisiblePanelIdsForCurrentLayout()
        var didChange = false

        for panel in panels.values {
            guard let browserPanel = panel as? BrowserPanel else { continue }
            let shouldBeVisible = visiblePanelIds.contains(browserPanel.id)
            let anchorView = browserPanel.portalAnchorView
            let snapshot = BrowserWindowPortalRegistry.debugSnapshot(for: browserPanel.webView)
            if shouldBeVisible {
                if snapshot?.visibleInUI == false {
                    BrowserWindowPortalRegistry.updateEntryVisibility(
                        for: browserPanel.webView,
                        visibleInUI: true,
                        zPriority: 2
                    )
                    didChange = true
                }
                let anchorReady = browserPortalAnchorReady(for: browserPanel)
                let portalReady = browserPortalReady(for: browserPanel)
                if anchorReady && !portalReady {
                    BrowserWindowPortalRegistry.synchronizeForAnchor(anchorView)
                    if browserPortalReady(for: browserPanel) {
                        BrowserWindowPortalRegistry.refresh(
                            webView: browserPanel.webView,
                            reason: reason
                        )
                        didChange = true
                    }
                } else if anchorReady && snapshot?.containerHidden == true {
                    BrowserWindowPortalRegistry.refresh(
                        webView: browserPanel.webView,
                        reason: reason
                    )
                    didChange = true
                }
            } else {
                // A keep-live slot is parked unhidden on purpose (C11-324).
                let portalNeedsHide =
                    snapshot?.visibleInUI == true ||
                    (snapshot?.containerHidden == false && snapshot?.keepLiveParked != true)
                if portalNeedsHide {
                    if snapshot?.visibleInUI == true {
                        BrowserWindowPortalRegistry.updateEntryVisibility(
                            for: browserPanel.webView,
                            visibleInUI: false,
                            zPriority: 0
                        )
                    }
                    BrowserWindowPortalRegistry.hide(
                        webView: browserPanel.webView,
                        source: reason
                    )
                    didChange = true
                }
            }
        }

        return didChange
    }

    private func browserPortalVisibilityNeedsFollowUp() -> Bool {
        let visiblePanelIds = renderedVisiblePanelIdsForCurrentLayout()

        for panel in panels.values {
            guard let browserPanel = panel as? BrowserPanel else { continue }
            guard visiblePanelIds.contains(browserPanel.id) else { continue }
            let anchorView = browserPanel.portalAnchorView
            let anchorReady =
                anchorView.window != nil &&
                anchorView.superview != nil &&
                anchorView.bounds.width > 1 &&
                anchorView.bounds.height > 1
            if !anchorReady ||
                browserPanel.webView.window == nil ||
                browserPanel.webView.superview == nil ||
                !BrowserWindowPortalRegistry.isWebView(browserPanel.webView, boundTo: anchorView) {
                return true
            }
        }

        return false
    }

    private func scheduleMovedTerminalRefresh(panelId: UUID) {
        guard terminalPanel(for: panelId) != nil else { return }

        // Force an NSViewRepresentable update after drag/move reparenting. This keeps
        // portal host binding current when a pane auto-closes during tab moves.
        terminalPanel(for: panelId)?.requestViewReattach()

        let runRefreshPass: (TimeInterval) -> Void = { [weak self] delay in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard let self, let panel = self.terminalPanel(for: panelId) else { return }
                panel.hostedView.reconcileGeometryNow()
                if panel.surface.surface != nil {
                    panel.surface.forceRefresh()
                }
                if panel.surface.surface == nil {
                    panel.surface.requestBackgroundSurfaceStartIfNeeded()
                }
            }
        }

        // Run once immediately and once on the next turn so rapid split close/reparent
        // sequences still get a post-layout redraw.
        runRefreshPass(0)
        runRefreshPass(0.03)
    }

    /// C11H-309: the panel bar's Close Others / to the Left / to the Right ask
    /// once for the whole batch, then close it as one batch, through the same
    /// path as the Area menu's Close Other Panels. c11 shows Bonsplit's
    /// simplified panel menu (`simplifiedTabContextMenu`), which omits these
    /// three, so today only Bonsplit's full menu reaches them. A workspace with
    /// no manager (tests only) has no card to show and keeps the per-panel gate.
    private func closePanelsFromPanelBar(_ bonsplitTabIds: [TabID], kind: PanelBatchCloseKind) {
        guard let manager = owningWorkspaceManager else {
            closePanels(bonsplitTabIds)
            return
        }
        manager.closePanelsWithConfirmation(
            bonsplitTabIds.compactMap { tabIdFromBonsplitTabId($0) },
            in: self,
            kind: kind,
            alwaysConfirm: false
        )
    }

    private func closePanels(_ bonsplitTabIds: [TabID], skipPinned: Bool = true) {
        PanelLineage.shared.withCloseBatch {
            for bonsplitTabId in bonsplitTabIds {
                if skipPinned,
                   let panelId = tabIdFromBonsplitTabId(bonsplitTabId),
                   pinnedPanelIds.contains(panelId) {
                    continue
                }
                _ = bonsplitController.closeTab(bonsplitTabId)
            }
        }
    }

    /// C11H-309: closes these panels without asking again (the caller asked
    /// once for all of them), reported to lineage observers as one batch.
    func forceClosePanels(_ panelIds: [UUID]) {
        PanelLineage.shared.withCloseBatch {
            for panelId in panelIds where panels[panelId] != nil {
                // `closePanel` falls back to the focused area's selected tab
                // when a panel's Bonsplit mapping has drifted; a batch closes
                // only the panels it was given.
                guard bonsplitTabIdFromTabId(panelId) != nil else { continue }
                _ = closePanel(panelId, force: true)
            }
        }
    }

    /// C11H-309: true when closing this panel alone would ask first, the same
    /// test the close gate (`shouldCloseTab`) applies: every hc terminal, and
    /// an exec shell that is running a command. Other panels never ask.
    func panelAsksBeforeClose(_ panelId: UUID) -> Bool {
        guard let terminal = terminalPanel(for: panelId) else { return false }
        return panelNeedsConfirmClose(panelId: panelId, fallbackNeedsConfirmClose: terminal.needsConfirmClose())
    }

    private func bonsplitTabIdsToLeft(of anchorBonsplitTabId: TabID, inPane paneId: PaneID) -> [TabID] {
        let bonsplitTabs = bonsplitController.tabs(inPane: paneId)
        guard let index = bonsplitTabs.firstIndex(where: { $0.id == anchorBonsplitTabId }) else { return [] }
        return Array(bonsplitTabs.prefix(index).map(\.id))
    }

    private func bonsplitTabIdsToRight(of anchorBonsplitTabId: TabID, inPane paneId: PaneID) -> [TabID] {
        let bonsplitTabs = bonsplitController.tabs(inPane: paneId)
        guard let index = bonsplitTabs.firstIndex(where: { $0.id == anchorBonsplitTabId }),
              index + 1 < bonsplitTabs.count else { return [] }
        return Array(bonsplitTabs.suffix(from: index + 1).map(\.id))
    }

    private func bonsplitTabIdsToCloseOthers(of anchorBonsplitTabId: TabID, inPane paneId: PaneID) -> [TabID] {
        bonsplitController.tabs(inPane: paneId)
            .map(\.id)
            .filter { $0 != anchorBonsplitTabId }
    }

    private func createTerminalToRight(of anchorBonsplitTabId: TabID, inPane paneId: PaneID) {
        MachinePicker.ask(.terminal) { [weak self] request in
            guard let self else { return }
            let targetIndex = self.insertionIndexToRight(of: anchorBonsplitTabId, inPane: paneId)
            guard let newPanel = self.newTerminalSurface(inPane: paneId, focus: true, machine: request) else { return }
            _ = self.reorderSurface(panelId: newPanel.id, toIndex: targetIndex)
        }
    }

    private func createBrowserToRight(of anchorBonsplitTabId: TabID, inPane paneId: PaneID, url: URL? = nil) {
        let targetIndex = insertionIndexToRight(of: anchorBonsplitTabId, inPane: paneId)
        let preferredProfileID = tabIdFromBonsplitTabId(anchorBonsplitTabId).flatMap { browserPanel(for: $0)?.profileID }
        guard let newPanel = newBrowserSurface(
            inPane: paneId,
            url: url,
            focus: true,
            preferredProfileID: preferredProfileID
        ) else { return }
        _ = reorderSurface(panelId: newPanel.id, toIndex: targetIndex)
    }

    private func duplicateBrowserToRight(anchorBonsplitTabId: TabID, inPane paneId: PaneID) {
        // C11H-353: a `c11 show` viewer is not copied into an ordinary panel
        // (the operator's profile, script on, no show guard).
        guard let panelId = tabIdFromBonsplitTabId(anchorBonsplitTabId),
              let browser = browserPanel(for: panelId), !browser.refusesAutomation else { return }
        let targetIndex = insertionIndexToRight(of: anchorBonsplitTabId, inPane: paneId)
        guard let newPanel = newBrowserSurface(
            inPane: paneId,
            url: browser.currentURL,
            focus: true,
            preferredProfileID: browser.profileID
        ) else { return }
        _ = reorderSurface(panelId: newPanel.id, toIndex: targetIndex)
    }

    private func promptRenamePanel(bonsplitTabId: TabID) {
        guard let panelId = tabIdFromBonsplitTabId(bonsplitTabId),
              let panel = panels[panelId] else { return }
        let currentTitle = panelCustomTitles[panelId] ?? panelTitles[panelId] ?? panel.displayTitle

        if AreaInteractionFeatureFlag.isEnabled {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let value = await self.presentTextInput(
                    panelId: panelId,
                    title: String(
                        localized: "dialog.renameTab.title",
                        defaultValue: "Rename Panel"
                    ),
                    message: String(
                        localized: "dialog.renameTab.message",
                        defaultValue: "Any text works. Longer titles are easier to find when many panels are open."
                    ),
                    defaultValue: currentTitle,
                    placeholder: String(
                        localized: "dialog.renameTab.placeholder",
                        defaultValue: "Panel name"
                    ),
                    confirmLabel: String(
                        localized: "alert.renameWorkspace.rename",
                        defaultValue: "Rename"
                    ),
                    validate: { _ in nil }
                )
                guard let value else { return }
                // Acceptance-time revalidation: the panel may have closed while the
                // card was visible between present and submit.
                guard self.panels[panelId] != nil else { return }
                self.setPanelCustomTitle(panelId: panelId, title: value)
            }
            return
        }

        let alert = NSAlert()
        alert.messageText = String(
            localized: "dialog.renameTab.title",
            defaultValue: "Rename Panel"
        )
        alert.informativeText = String(
            localized: "dialog.renameTab.message",
            defaultValue: "Any text works. Longer titles are easier to find when many panels are open."
        )
        let input = NSTextField(string: currentTitle)
        input.placeholderString = String(
            localized: "dialog.renameTab.placeholder",
            defaultValue: "Panel name"
        )
        input.frame = NSRect(x: 0, y: 0, width: 240, height: 22)
        alert.accessoryView = input
        alert.addButton(withTitle: String(
            localized: "alert.renameWorkspace.rename",
            defaultValue: "Rename"
        ))
        alert.addButton(withTitle: String(
            localized: "dialog.pane.confirm.cancel",
            defaultValue: "Cancel"
        ))
        let alertWindow = alert.window
        alertWindow.initialFirstResponder = input
        DispatchQueue.main.async {
            alertWindow.makeFirstResponder(input)
            input.selectText(nil)
        }
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        setPanelCustomTitle(panelId: panelId, title: input.stringValue)
    }

    private enum PanelMoveDestination {
        case newWorkspaceInCurrentWindow
        case selectedWorkspaceInNewWindow
        case existingWorkspace(UUID)
    }

    private func promptMovePanel(bonsplitTabId: TabID) {
        guard let panelId = tabIdFromBonsplitTabId(bonsplitTabId),
              let app = AppDelegate.shared else { return }

        let currentWindowId = app.workspaceManagerFor(workspaceId: id).flatMap { app.windowId(for: $0) }
        let workspaceTargets = app.workspaceMoveTargets(
            excludingWorkspaceId: id,
            referenceWindowId: currentWindowId
        )

        var options: [(title: String, destination: PanelMoveDestination)] = [
            (String(localized: "dialog.moveTab.newWorkspaceCurrentWindow", defaultValue: "New Workspace in This Window"), .newWorkspaceInCurrentWindow),
            (String(localized: "dialog.moveTab.selectedWorkspaceNewWindow", defaultValue: "New Window"), .selectedWorkspaceInNewWindow),
        ]
        options.append(contentsOf: workspaceTargets.map { target in
            (target.label, .existingWorkspace(target.workspaceId))
        })

        let alert = NSAlert()
        alert.messageText = String(localized: "dialog.moveTab.title", defaultValue: "Move Panel")
        alert.informativeText = String(localized: "dialog.moveTab.message", defaultValue: "Pick a destination.")
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 26), pullsDown: false)
        for option in options {
            popup.addItem(withTitle: option.title)
        }
        popup.selectItem(at: 0)
        alert.accessoryView = popup
        alert.addButton(withTitle: String(localized: "dialog.moveTab.move", defaultValue: "Move"))
        alert.addButton(withTitle: String(localized: "dialog.pane.confirm.cancel", defaultValue: "Cancel"))

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let selectedIndex = max(0, min(popup.indexOfSelectedItem, options.count - 1))
        let destination = options[selectedIndex].destination

        let moved: Bool
        switch destination {
        case .newWorkspaceInCurrentWindow:
            guard let manager = app.workspaceManagerFor(workspaceId: id) else { return }
            let workspace = manager.addWorkspace(select: true)
            moved = app.moveSurface(
                panelId: panelId,
                toWorkspace: workspace.id,
                focus: true,
                focusWindow: false
            )

        case .selectedWorkspaceInNewWindow:
            let newWindowId = app.createMainWindow()
            guard let destinationManager = app.workspaceManagerFor(windowId: newWindowId),
                  let destinationWorkspaceId = destinationManager.selectedWorkspaceId else {
                return
            }
            moved = app.moveSurface(
                panelId: panelId,
                toWorkspace: destinationWorkspaceId,
                focus: true,
                focusWindow: true
            )
            if !moved {
                _ = app.closeMainWindow(windowId: newWindowId)
            }

        case .existingWorkspace(let workspaceId):
            moved = app.moveSurface(
                panelId: panelId,
                toWorkspace: workspaceId,
                focus: true,
                focusWindow: true
            )
        }

        if !moved {
            let failure = NSAlert()
            failure.alertStyle = .warning
            failure.messageText = String(localized: "dialog.moveFailed.title", defaultValue: "Move Failed")
            failure.informativeText = String(localized: "dialog.moveFailed.message", defaultValue: "c11 couldn't move this panel where you asked.")
            failure.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))
            _ = failure.runModal()
        }
    }

    private func handleExternalTabDrop(_ request: BonsplitController.ExternalTabDropRequest) -> Bool {
        guard let app = AppDelegate.shared else { return false }
#if DEBUG
        let dropStart = ProcessInfo.processInfo.systemUptime
#endif

        let targetPane: PaneID
        let targetIndex: Int?
        let splitTarget: (orientation: SplitOrientation, insertFirst: Bool)?
#if DEBUG
        let destinationLabel: String
#endif

        switch request.destination {
        case .insert(let paneId, let index):
            targetPane = paneId
            targetIndex = index
            splitTarget = nil
#if DEBUG
            destinationLabel = "insert pane=\(paneId.id.uuidString.prefix(5)) index=\(index.map(String.init) ?? "nil")"
#endif
        case .split(let paneId, let orientation, let insertFirst):
            targetPane = paneId
            targetIndex = nil
            splitTarget = (orientation, insertFirst)
#if DEBUG
            destinationLabel = "split pane=\(paneId.id.uuidString.prefix(5)) orientation=\(orientation.rawValue) insertFirst=\(insertFirst ? 1 : 0)"
#endif
        }

        #if DEBUG
        dlog(
            "split.externalDrop.begin ws=\(id.uuidString.prefix(5)) tab=\(request.tabId.uuid.uuidString.prefix(5)) " +
            "sourcePane=\(request.sourcePaneId.id.uuidString.prefix(5)) destination=\(destinationLabel)"
        )
        #endif
        let moved = app.moveBonsplitTab(
            bonsplitTabId: request.tabId.uuid,
            toWorkspace: id,
            targetPane: targetPane,
            targetIndex: targetIndex,
            splitTarget: splitTarget,
            focus: true,
            focusWindow: true
        )
#if DEBUG
        dlog(
            "split.externalDrop.end ws=\(id.uuidString.prefix(5)) tab=\(request.tabId.uuid.uuidString.prefix(5)) " +
            "moved=\(moved ? 1 : 0) elapsedMs=\(debugElapsedMs(since: dropStart))"
        )
#endif
        return moved
    }

}

// MARK: - BonsplitDelegate

extension Workspace: BonsplitDelegate {
    @MainActor
    private func shouldCloseWorkspaceOnLastSurface(for bonsplitTabId: TabID) -> Bool {
        let manager = owningWorkspaceManager ?? AppDelegate.shared?.workspaceManagerFor(workspaceId: id) ?? AppDelegate.shared?.workspaceManager
        guard panels.count <= 1,
              tabIdFromBonsplitTabId(bonsplitTabId) != nil,
              let manager,
              manager.workspaces.contains(where: { $0.id == id }) else {
            return false
        }
        return true
    }

    @MainActor
    private func confirmClosePanel(for bonsplitTabId: TabID) async -> Bool {
        // Route through the workspace-scoped pane-interaction runtime so the
        // confirmation appears as an overlay anchored to the panel being closed,
        // rather than a window-centered NSAlert (plan §3.4, §4.3). Falls back to
        // the legacy NSAlert when the feature is disabled or no panel is
        // resolvable (defensive; the tab was already deselected).
        let copy = Self.panelCloseCopy(
            endsSession: tabIdFromBonsplitTabId(bonsplitTabId).map { closeEndsHCSession(panelIds: [$0]) } ?? false
        )
        if AreaInteractionFeatureFlag.isEnabled,
           let panelId = tabIdFromBonsplitTabId(bonsplitTabId) {
            return await presentConfirmClose(
                panelId: panelId,
                title: copy.title,
                message: copy.message,
                source: .local,
                confirmLabel: copy.confirmLabel
            )
        }

        // Legacy NSAlert path — kept as a rollback/fallback. Cancel is the
        // first button, so Return and Escape keep the tab; closing takes a click.
        let alert = NSAlert()
        alert.messageText = copy.title
        alert.informativeText = copy.message
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "dialog.closeTab.cancel", defaultValue: "Cancel"))
        alert.addButton(withTitle: copy.confirmLabel ?? String(localized: "dialog.closeTab.close", defaultValue: "Close"))
            .hasDestructiveAction = true

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            return await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { response in
                    continuation.resume(returning: response == .alertSecondButtonReturn)
                }
            }
        }

        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Two yields let a host that is already mounting mark the card visible.
    /// If it never does, mount on the window that owns this workspace. If that
    /// window is not on screen, release the confirm as cancel so the
    /// pending-close guard cannot swallow the next X.
    func reconcileUnmountedPanelConfirm(panelId: UUID) async {
        await Task.yield()
        await Task.yield()
        guard !Task.isCancelled else { return }
        guard let window = PanelConfirmUnmountedWatch.begin(
            panelId: panelId,
            runtime: paneInteractionRuntime,
            workspaceId: id,
            owner: { CloseOverlayFallback.ownerState(of: self.owningWorkspaceManager?.window) }
        ) else { return }
        if mountPanelConfirmFallback(panelId: panelId, window: window) {
            await Task.yield()
            await Task.yield()
            guard !Task.isCancelled else { return }
            if paneInteractionRuntime.isConfirmCardVisible(panelId: panelId) { return }
        } else {
            CloseLog.overlayUnmounted(
                scope: "panel",
                workspace: id,
                reason: CloseOverlayFallback.unmountedOwnerReason(
                    owner: .onScreen(window),
                    hasUsableContent: false
                )
            )
        }
        guard !Task.isCancelled else { return }
        PanelConfirmUnmountedWatch.releaseIfStillUnmounted(
            panelId: panelId,
            runtime: paneInteractionRuntime
        )
    }

    /// Owning-window card for a panel confirm whose own host never appeared.
    /// The host removes itself once the interaction goes idle. A window that
    /// is not on screen is not a mount target.
    @discardableResult
    private func mountPanelConfirmFallback(panelId: UUID, window: NSWindow) -> Bool {
        guard let placement = CloseOverlayFallback.themePlacement(in: window) else {
            return false
        }
        let host = AreaInteractionOverlayHost(panelId: panelId, runtime: paneInteractionRuntime)
        host.removesFromSuperviewWhenIdle = true
        host.frame = placement.frame
        host.autoresizingMask = [.width, .height]
        placement.theme.addSubview(host, positioned: .above, relativeTo: nil)
        CloseLog.fallback(scope: "panel", workspace: id)
        return true
    }

    /// Present a .confirm pane interaction on the given panel and await the
    /// user's decision. Returns `true` only on explicit accept — .cancelled and
    /// .dismissed both map to `false` so callers don't fire close actions on a
    /// panel whose state may have drifted (§2 acceptance-time revalidation).
    /// It closes one tab, so the card starts on Close.
    @MainActor
    func presentConfirmClose(
        panelId: UUID,
        title: String,
        message: String,
        source: InteractionSource,
        dedupeToken: String? = nil,
        confirmLabel: String? = nil
    ) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let content = ConfirmContent(
                title: title,
                message: message.isEmpty ? nil : message,
                confirmLabel: confirmLabel ?? String(localized: "dialog.pane.confirm.close", defaultValue: "Close"),
                cancelLabel: String(localized: "dialog.pane.confirm.cancel", defaultValue: "Cancel"),
                role: .destructive,
                defaultSelection: .confirm,
                source: source,
                completion: { result in
                    cont.resume(returning: result == .confirmed)
                }
            )
            paneInteractionRuntime.present(
                panelId: panelId,
                interaction: .confirm(content),
                dedupeToken: dedupeToken
            )
        }
    }

    /// Present the workspace-scoped close confirmation overlay and await the
    /// user's decision. Returns `true` only on explicit accept — `.cancelled`
    /// and `.dismissed` both map to `false` so callers don't fire teardown on
    /// a workspace whose state may have drifted (e.g. closed mid-prompt).
    ///
    /// The overlay is anchored on this workspace's content area (sidebar
    /// stays visible). At most one workspace-close interaction can be active
    /// per workspace; re-presenting while one is live dismisses the existing
    /// one with `.dismissed`. The card starts on Cancel unless
    /// `defaultsToClose`, which callers pass when the close takes one tab.
    @MainActor
    func presentConfirmCloseWorkspace(
        title: String,
        message: String,
        inventory: WorkspaceCloseInventory? = nil,
        defaultsToClose: Bool = false,
        source: InteractionSource,
        dedupeToken: String? = nil,
        confirmLabel: String? = nil
    ) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let content = ConfirmContent(
                title: title,
                message: message.isEmpty ? nil : message,
                workspaceInventory: inventory,
                confirmLabel: confirmLabel ?? String(
                    localized: "dialog.closeWorkspace.confirmButton",
                    defaultValue: "Close Workspace"
                ),
                cancelLabel: String(
                    localized: "dialog.pane.confirm.cancel",
                    defaultValue: "Cancel"
                ),
                role: .destructive,
                style: .standard,
                defaultSelection: defaultsToClose ? .confirm : nil,
                source: source,
                completion: { result in
                    cont.resume(returning: result == .confirmed)
                }
            )
            workspaceCloseInteractionRuntime.present(
                content: content,
                dedupeToken: dedupeToken
            )
        }
    }

    /// Present a `.textInput` pane interaction on the given panel and await the
    /// user's submitted value. Returns `nil` if the user cancelled or the
    /// interaction was dismissed (panel torn down, workspace closed, etc.) so
    /// callers can no-op instead of applying stale input.
    ///
    /// `validate` is invoked on each submit attempt; returning a non-nil string
    /// keeps the card visible with the given error below the field and does not
    /// resolve the continuation. Return `nil` to accept the value.
    @MainActor
    func presentTextInput(
        panelId: UUID,
        title: String,
        message: String?,
        defaultValue: String,
        placeholder: String?,
        confirmLabel: String = String(
            localized: "dialog.pane.textInput.submit",
            defaultValue: "OK"
        ),
        cancelLabel: String = String(
            localized: "dialog.pane.confirm.cancel",
            defaultValue: "Cancel"
        ),
        validate: @escaping (String) -> String?,
        source: InteractionSource = .local,
        dedupeToken: String? = nil
    ) async -> String? {
        await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            let content = TextInputContent(
                title: title,
                message: message,
                placeholder: placeholder,
                defaultValue: defaultValue,
                confirmLabel: confirmLabel,
                cancelLabel: cancelLabel,
                validate: validate,
                source: source,
                completion: { result in
                    switch result {
                    case .submitted(let value): cont.resume(returning: value)
                    case .cancelled, .dismissed: cont.resume(returning: nil)
                    }
                }
            )
            paneInteractionRuntime.present(
                panelId: panelId,
                interaction: .textInput(content),
                dedupeToken: dedupeToken
            )
        }
    }

    /// Apply the side-effects of selecting a tab (unfocus others, focus this panel, update state).
    /// bonsplit doesn't always emit didSelectTab for programmatic selection paths (e.g. createTab).
    private func applyPanelSelection(
        bonsplitTabId: TabID,
        inPane pane: PaneID,
        reassertAppKitFocus: Bool = true,
        focusIntent: PanelFocusIntent? = nil,
        previousTerminalHostedView: GhosttySurfaceScrollView? = nil
    ) {
        pendingPanelSelection = PendingPanelSelectionRequest(
            bonsplitTabId: bonsplitTabId,
            pane: pane,
            reassertAppKitFocus: reassertAppKitFocus,
            focusIntent: focusIntent,
            previousTerminalHostedView: previousTerminalHostedView
        )
        guard !isApplyingPanelSelection else { return }
        isApplyingPanelSelection = true
        defer {
            isApplyingPanelSelection = false
            pendingPanelSelection = nil
        }

        var iterations = 0
        while let request = pendingPanelSelection {
            pendingPanelSelection = nil
            iterations += 1
            if iterations > 8 { break }
            applyPanelSelectionNow(
                bonsplitTabId: request.bonsplitTabId,
                inPane: request.pane,
                reassertAppKitFocus: request.reassertAppKitFocus,
                focusIntent: request.focusIntent,
                previousTerminalHostedView: request.previousTerminalHostedView
            )
        }

        // C11-228: a tab selected inside a hidden workspace must stay throttled;
        // its view may never update (a new panel starts `.active`).
        if let owningWorkspaceManager {
            applyPanelVisibility(workspaceVisible: owningWorkspaceManager.selectedWorkspaceId == id)
        }

        // C11-243: tab switch / pane focus changes what the operator is seeing.
        PanelSeenTracker.shared.refresh()
    }

    private func applyPanelSelectionNow(
        bonsplitTabId: TabID,
        inPane pane: PaneID,
        reassertAppKitFocus: Bool,
        focusIntent: PanelFocusIntent?,
        previousTerminalHostedView: GhosttySurfaceScrollView?
    ) {
        let previousFocusedPanelId = focusedPanelId
#if DEBUG
        let focusedPaneBefore = bonsplitController.focusedPaneId.map { String($0.id.uuidString.prefix(5)) } ?? "nil"
        let selectedTabBefore = bonsplitController.focusedPaneId
            .flatMap { bonsplitController.selectedTab(inPane: $0)?.id }
            .map { String($0.uuid.uuidString.prefix(5)) } ?? "nil"
        dlog(
            "focus.split.apply.begin workspace=\(id.uuidString.prefix(5)) " +
            "pane=\(pane.id.uuidString.prefix(5)) tab=\(bonsplitTabId.uuid.uuidString.prefix(5)) " +
            "focusedPane=\(focusedPaneBefore) selectedTab=\(selectedTabBefore) " +
            "reassert=\(reassertAppKitFocus ? 1 : 0)"
        )
#endif
        if bonsplitController.allPaneIds.contains(pane) {
            if bonsplitController.focusedPaneId != pane {
                bonsplitController.focusPane(pane)
            }
            if bonsplitController.tabs(inPane: pane).contains(where: { $0.id == bonsplitTabId }),
               bonsplitController.selectedTab(inPane: pane)?.id != bonsplitTabId {
                bonsplitController.selectTab(bonsplitTabId)
            }
        }

        let focusedPane: PaneID
        let selectedBonsplitTabId: TabID
        if let currentPane = bonsplitController.focusedPaneId,
           let currentBonsplitTabId = bonsplitController.selectedTab(inPane: currentPane)?.id {
            focusedPane = currentPane
            selectedBonsplitTabId = currentBonsplitTabId
        } else if bonsplitController.tabs(inPane: pane).contains(where: { $0.id == bonsplitTabId }) {
            focusedPane = pane
            selectedBonsplitTabId = bonsplitTabId
            bonsplitController.focusPane(focusedPane)
            bonsplitController.selectTab(selectedBonsplitTabId)
        } else {
            return
        }

        // Focus the selected panel, but keep the previously focused terminal active while a
        // newly created split terminal is still unattached.
        guard let selectedPanelId = tabIdFromBonsplitTabId(selectedBonsplitTabId) else {
            return
        }
        let effectiveFocusedPanelId = effectiveSelectedPanelId(inPane: focusedPane) ?? selectedPanelId
        guard let panel = panels[effectiveFocusedPanelId] else {
            return
        }

        if debugStressPreloadSelectionDepth > 0 {
            if let terminalPanel = panel as? TerminalPanel {
                terminalPanel.requestViewReattach()
                scheduleTerminalGeometryReconcile()
                terminalPanel.surface.requestBackgroundSurfaceStartIfNeeded()
            }
            return
        }

        if shouldTreatCurrentEventAsExplicitFocusIntent() {
            markExplicitFocusIntent(on: effectiveFocusedPanelId)
        }
        let activationIntent = focusIntent ?? panel.preferredFocusIntentForActivation()
        panel.prepareFocusIntentForActivation(activationIntent)
        let panelId = effectiveFocusedPanelId

        syncPinnedStateForPanel(selectedBonsplitTabId, panelId: selectedPanelId)
        syncUnreadBadgeStateForPanel(selectedPanelId)

        // Unfocus all other panels
        for (id, p) in panels where id != effectiveFocusedPanelId {
            p.unfocus()
        }

        if let focusWindow = activationWindow(for: panel) {
            yieldForeignOwnedFocusIfNeeded(
                in: focusWindow,
                targetPanelId: panelId,
                targetIntent: activationIntent
            )
        }

        activatePanel(
            panel,
            focusIntent: activationIntent,
            reassertAppKitFocus: reassertAppKitFocus
        )
        let focusIntentAllowsBrowserOmnibarAutofocus =
            shouldTreatCurrentEventAsExplicitFocusIntent() ||
            TerminalController.socketCommandAllowsInAppFocusMutations()
        if let browserPanel = panel as? BrowserPanel,
           shouldAllowBrowserOmnibarAutofocus(for: activationIntent),
           previousFocusedPanelId != panelId || focusIntentAllowsBrowserOmnibarAutofocus {
            maybeAutoFocusBrowserAddressBarOnPanelFocus(browserPanel, trigger: .standard)
        }
        if let terminalPanel = panel as? TerminalPanel {
            rememberTerminalConfigInheritanceSource(terminalPanel)
        }
        let isManuallyUnread = manualUnreadPanelIds.contains(panelId)
        let markedAt = manualUnreadMarkedAt[panelId]
        if Self.shouldClearManualUnread(
            previousFocusedPanelId: previousFocusedPanelId,
            nextFocusedPanelId: panelId,
            isManuallyUnread: isManuallyUnread,
            markedAt: markedAt
        ) {
            triggerFocusFlash(panelId: panelId)
            let clearDelay = Self.manualUnreadClearDelayAfterFocusFlash
            if clearDelay <= 0 {
                clearManualUnread(panelId: panelId)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + clearDelay) { [weak self] in
                    self?.clearManualUnread(panelId: panelId)
                }
            }
        }

        // Converge AppKit first responder with bonsplit's selected tab in the focused pane.
        // Without this, keyboard input can remain on a different terminal than the blue tab indicator.
        if reassertAppKitFocus, let terminalPanel = panel as? TerminalPanel {
            if shouldMoveTerminalSurfaceFocus(for: activationIntent),
               !terminalPanel.hostedView.isSurfaceViewFirstResponder() {
#if DEBUG
                let previousExists = previousTerminalHostedView != nil ? 1 : 0
                dlog(
                    "focus.split.moveFocus workspace=\(id.uuidString.prefix(5)) " +
                    "panel=\(panelId.uuidString.prefix(5)) previousExists=\(previousExists) " +
                    "to=\(panelId.uuidString.prefix(5))"
                )
#endif
                terminalPanel.hostedView.moveFocus(from: previousTerminalHostedView)
            }
#if DEBUG
            dlog(
                "focus.split.ensureFocus workspace=\(id.uuidString.prefix(5)) " +
                "panel=\(panelId.uuidString.prefix(5)) pane=\(focusedPane.id.uuidString.prefix(5)) " +
                "tab=\(selectedBonsplitTabId.uuid.uuidString.prefix(5)) intent=\(String(describing: activationIntent))"
            )
#endif
            terminalPanel.hostedView.ensureFocus(for: id, surfaceId: panelId)
        }

        if shouldRestoreFocusIntentAfterActivation(activationIntent) {
            _ = panel.restoreFocusIntent(activationIntent)
        }

        // Update current directory if this is a terminal
        if let dir = panelDirectories[panelId] {
            currentDirectory = dir
            noteCurrentDirectorySource(panelId: panelId)
        }
        gitBranch = panelGitBranches[panelId]
        pullRequest = panelPullRequests[panelId]

        // Post notification
        NotificationCenter.default.post(
            name: .ghosttyDidFocusSurface,
            object: nil,
            userInfo: [
                GhosttyNotificationKey.workspaceId: self.id,
                GhosttyNotificationKey.surfaceId: panelId
            ]
        )
#if DEBUG
        let prevPanelShort = previousFocusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        dlog(
            "focus.split.apply.end workspace=\(id.uuidString.prefix(5)) " +
            "panel=\(panelId.uuidString.prefix(5)) type=\(String(describing: type(of: panel))) " +
            "focusedPane=\(focusedPane.id.uuidString.prefix(5)) selectedTab=\(selectedBonsplitTabId.uuid.uuidString.prefix(5)) " +
            "prevPanel=\(prevPanelShort)"
        )
#endif
    }

    private func activatePanel(
        _ panel: any Panel,
        focusIntent: PanelFocusIntent,
        reassertAppKitFocus: Bool
    ) {
        if let terminalPanel = panel as? TerminalPanel {
            let shouldFocusTerminalSurface = shouldMoveTerminalSurfaceFocus(for: focusIntent)
            terminalPanel.surface.setFocus(shouldFocusTerminalSurface)
            terminalPanel.hostedView.setActive(true)
            if reassertAppKitFocus && shouldFocusTerminalSurface {
                terminalPanel.focus()
            }
            return
        }

        if let browserPanel = panel as? BrowserPanel {
            guard shouldFocusBrowserWebView(for: focusIntent) else { return }
            browserPanel.focus()
            return
        }

        if reassertAppKitFocus {
            panel.focus()
        }
    }

    private func activationWindow(for panel: any Panel) -> NSWindow? {
        if let terminalPanel = panel as? TerminalPanel {
            return terminalPanel.surface.uiWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        }
        if let browserPanel = panel as? BrowserPanel {
            return browserPanel.webView.window ?? browserPanel.portalAnchorView.window ?? NSApp.keyWindow ?? NSApp.mainWindow
        }
        return NSApp.keyWindow ?? NSApp.mainWindow
    }

    private func yieldForeignOwnedFocusIfNeeded(
        in window: NSWindow,
        targetPanelId: UUID,
        targetIntent: PanelFocusIntent
    ) {
        guard let firstResponder = window.firstResponder else { return }

        for (panelId, panel) in panels where panelId != targetPanelId {
            guard let ownedIntent = panel.ownedFocusIntent(for: firstResponder, in: window) else { continue }
#if DEBUG
            dlog(
                "focus.handoff.begin workspace=\(id.uuidString.prefix(5)) " +
                "fromPanel=\(panelId.uuidString.prefix(5)) toPanel=\(targetPanelId.uuidString.prefix(5)) " +
                "fromIntent=\(String(describing: ownedIntent)) toIntent=\(String(describing: targetIntent))"
            )
#endif
            _ = panel.yieldFocusIntent(ownedIntent, in: window)
            return
        }
    }

    private func shouldMoveTerminalSurfaceFocus(for intent: PanelFocusIntent) -> Bool {
        switch intent {
        case .terminal(.findField):
            return false
        default:
            return true
        }
    }

    private func shouldFocusBrowserWebView(for intent: PanelFocusIntent) -> Bool {
        switch intent {
        case .browser(.addressBar), .browser(.findField):
            return false
        default:
            return true
        }
    }

    private func shouldAllowBrowserOmnibarAutofocus(for intent: PanelFocusIntent) -> Bool {
        switch intent {
        case .browser(.webView), .panel:
            return true
        default:
            return false
        }
    }

    private func shouldRestoreFocusIntentAfterActivation(_ intent: PanelFocusIntent) -> Bool {
        switch intent {
        case .browser(.addressBar), .browser(.findField), .terminal(.findField):
            return true
        case .panel, .browser(.webView), .terminal(.surface):
            return false
        }
    }

    private func beginNonFocusSplitFocusReassert(
        preferredPanelId: UUID,
        splitPanelId: UUID
    ) -> UInt64 {
        nonFocusSplitFocusReassertGeneration &+= 1
        let generation = nonFocusSplitFocusReassertGeneration
        pendingNonFocusSplitFocusReassert = PendingNonFocusSplitFocusReassert(
            generation: generation,
            preferredPanelId: preferredPanelId,
            splitPanelId: splitPanelId
        )
        return generation
    }

    private func matchesPendingNonFocusSplitFocusReassert(
        generation: UInt64,
        preferredPanelId: UUID,
        splitPanelId: UUID
    ) -> Bool {
        guard let pending = pendingNonFocusSplitFocusReassert else { return false }
        return pending.generation == generation &&
            pending.preferredPanelId == preferredPanelId &&
            pending.splitPanelId == splitPanelId
    }

    private func clearNonFocusSplitFocusReassert(generation: UInt64? = nil) {
        guard let pending = pendingNonFocusSplitFocusReassert else { return }
        if let generation, pending.generation != generation { return }
        pendingNonFocusSplitFocusReassert = nil
    }

    private func shouldTreatCurrentEventAsExplicitFocusIntent() -> Bool {
        guard let eventType = NSApp.currentEvent?.type else { return false }
        switch eventType {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp, .keyDown, .keyUp, .scrollWheel,
             .gesture, .magnify, .rotate, .swipe:
            return true
        default:
            return false
        }
    }

    private func markExplicitFocusIntent(on panelId: UUID) {
        guard let pending = pendingNonFocusSplitFocusReassert,
              pending.splitPanelId == panelId else {
            return
        }
        pendingNonFocusSplitFocusReassert = nil
    }

    func splitTabBar(_ controller: BonsplitController, shouldCloseTab bonsplitTab: Bonsplit.Tab, inPane pane: PaneID) -> Bool {
        func recordPostCloseSelection() {
            let bonsplitTabs = controller.tabs(inPane: pane)
            guard let idx = bonsplitTabs.firstIndex(where: { $0.id == bonsplitTab.id }) else {
                postCloseSelectBonsplitTabId.removeValue(forKey: bonsplitTab.id)
                return
            }

            if let selectedBonsplitTabId = controller.selectedTab(inPane: pane)?.id,
               selectedBonsplitTabId != bonsplitTab.id {
                postCloseSelectBonsplitTabId[bonsplitTab.id] = selectedBonsplitTabId
                return
            }

            let target: TabID? = {
                if idx + 1 < bonsplitTabs.count { return bonsplitTabs[idx + 1].id }
                if idx > 0 { return bonsplitTabs[idx - 1].id }
                return nil
            }()

            if let target {
                postCloseSelectBonsplitTabId[bonsplitTab.id] = target
            } else {
                postCloseSelectBonsplitTabId.removeValue(forKey: bonsplitTab.id)
            }
        }

        let explicitUserClose = explicitUserCloseBonsplitTabIds.remove(bonsplitTab.id) != nil

        if forceCloseBonsplitTabIds.contains(bonsplitTab.id) {
            stageClosedBrowserRestoreSnapshotIfNeeded(for: bonsplitTab, inPane: pane)
            recordPostCloseSelection()
            return true
        }

        if let panelId = tabIdFromBonsplitTabId(bonsplitTab.id),
           pinnedPanelIds.contains(panelId) {
            CloseLog.request(
                panel: panelId,
                workspace: id,
                explicit: explicitUserClose,
                lastSurface: shouldCloseWorkspaceOnLastSurface(for: bonsplitTab.id),
                needsConfirm: false,
                route: "pinned"
            )
            clearStagedClosedBrowserRestoreSnapshot(for: bonsplitTab.id)
            NSSound.beep()
            return false
        }

        if explicitUserClose && shouldCloseWorkspaceOnLastSurface(for: bonsplitTab.id) {
            clearStagedClosedBrowserRestoreSnapshot(for: bonsplitTab.id)
            // The workspace-confirm path logs this request. Logging here too
            // would record two routes for one click.
            owningWorkspaceManager?.closeWorkspaceWithConfirmation(
                self,
                panelId: tabIdFromBonsplitTabId(bonsplitTab.id),
                explicit: true,
                lastSurface: true
            )
            return false
        }

        // Check if the panel needs close confirmation
        guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id),
              let terminalPanel = terminalPanel(for: panelId) else {
            stageClosedBrowserRestoreSnapshotIfNeeded(for: bonsplitTab, inPane: pane)
            recordPostCloseSelection()
            return true
        }

        // If confirmation is required, Bonsplit will call into this delegate and we must return false.
        // Show an app-level confirmation, then re-attempt the close with forceCloseTabIds to bypass
        // this gating on the second pass.
        if panelNeedsConfirmClose(panelId: panelId, fallbackNeedsConfirmClose: terminalPanel.needsConfirmClose()) {
            clearStagedClosedBrowserRestoreSnapshot(for: bonsplitTab.id)
            if pendingCloseConfirmBonsplitTabIds.contains(bonsplitTab.id) {
                // The card stayed armed while its tab was hidden (review 2,
                // option a). Bring that tab forward so the same card is on
                // screen. A visible card still ignores the repeat click.
                if !paneInteractionRuntime.isConfirmCardVisible(panelId: panelId),
                   bonsplitController.selectedTab(inPane: pane)?.id != bonsplitTab.id {
                    bonsplitController.selectTab(bonsplitTab.id)
                    CloseLog.request(
                        panel: panelId,
                        workspace: id,
                        explicit: explicitUserClose,
                        lastSurface: false,
                        needsConfirm: true,
                        route: "pendingReveal"
                    )
                    return false
                }
                CloseLog.request(
                    panel: panelId,
                    workspace: id,
                    explicit: explicitUserClose,
                    lastSurface: false,
                    needsConfirm: true,
                    route: "pendingSkip"
                )
                return false
            }

            CloseLog.request(
                panel: panelId,
                workspace: id,
                explicit: explicitUserClose,
                lastSurface: false,
                needsConfirm: true,
                route: "panelConfirm"
            )
            pendingCloseConfirmBonsplitTabIds.insert(bonsplitTab.id)
            let bonsplitTabId = bonsplitTab.id
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    defer { self.pendingCloseConfirmBonsplitTabIds.remove(bonsplitTabId) }

                    // If the tab disappeared while we were scheduling, do nothing.
                    guard let livePanelId = self.tabIdFromBonsplitTabId(bonsplitTabId) else { return }

                    // C11-117: clicking X on a background pane-tab anchors the
                    // confirm overlay on a panel that isn't on-screen (the pane
                    // only renders the selected tab's panel), so the operator
                    // doesn't see the dialog until they manually click the tab.
                    // Bring the tab to the front first so the overlay mounts
                    // where the operator is looking.
                    if self.bonsplitController.selectedTab(inPane: pane)?.id != bonsplitTabId {
                        self.bonsplitController.selectTab(bonsplitTabId)
                    }

                    let watchdog = Task { @MainActor [weak self] in
                        await self?.reconcileUnmountedPanelConfirm(panelId: livePanelId)
                    }
                    let confirmed = await self.confirmClosePanel(for: bonsplitTabId)
                    watchdog.cancel()
                    guard confirmed else { return }

                    self.forceCloseBonsplitTabIds.insert(bonsplitTabId)
                    self.bonsplitController.closeTab(bonsplitTabId)
                }
            }

            return false
        }

        CloseLog.request(
            panel: panelId,
            workspace: id,
            explicit: explicitUserClose,
            lastSurface: shouldCloseWorkspaceOnLastSurface(for: bonsplitTab.id),
            needsConfirm: false,
            route: "direct"
        )
        clearStagedClosedBrowserRestoreSnapshot(for: bonsplitTab.id)
        recordPostCloseSelection()
        return true
    }

    func splitTabBar(_ controller: BonsplitController, didCloseTab bonsplitTabId: TabID, fromPane pane: PaneID) {
        reconcileClosedAreasAndRepaintDividers(controller)
        forceCloseBonsplitTabIds.remove(bonsplitTabId)
        let selectBonsplitTabId = postCloseSelectBonsplitTabId.removeValue(forKey: bonsplitTabId)
        let closedBrowserRestoreSnapshot = pendingClosedBrowserRestoreSnapshots.removeValue(forKey: bonsplitTabId)
        let isDetaching = detachingBonsplitTabIds.remove(bonsplitTabId) != nil || isDetachingCloseTransaction

        // Clean up our panel
        guard let panelId = tabIdFromBonsplitTabId(bonsplitTabId) else {
            #if DEBUG
            NSLog("[Workspace] didCloseTab: no panelId for tabId")
            #endif
            scheduleTerminalGeometryReconcile()
            if !isDetaching {
                scheduleFocusReconcile()
            }
            return
        }

        #if DEBUG
        NSLog("[Workspace] didCloseTab panelId=\(panelId) remainingPanels=\(panels.count - 1) remainingPanes=\(controller.allPaneIds.count)")
        #endif

        let panel = panels[panelId]

        if isDetaching, let panel {
            let browserPanel = panel as? BrowserPanel
            let cachedTitle = panelTitles[panelId]
            let transferFallbackTitle = cachedTitle ?? panel.displayTitle
            pendingDetachedSurfaces[bonsplitTabId] = DetachedPanelTransfer(
                panelId: panelId,
                panel: panel,
                title: resolvedPanelTitle(panelId: panelId, fallback: transferFallbackTitle),
                icon: panel.displayIcon,
                iconImageData: browserPanel?.faviconPNGData,
                kind: panelKindName(for: panel),
                isLoading: browserPanel?.isLoading ?? false,
                isPinned: pinnedPanelIds.contains(panelId),
                directory: panelDirectories[panelId],
                cachedTitle: cachedTitle,
                customTitle: panelCustomTitles[panelId],
                customColor: panelCustomColors[panelId],
                panelIcon: panelIcon(panelId: panelId),
                metadata: PanelMetadataStore.shared.surfaceEntry(workspaceId: id, surfaceId: panelId),
                manuallyUnread: manualUnreadPanelIds.contains(panelId),
                derivedActivity: derivedActivityByPanel[panelId],
                isAgentCold: coldAgentSurfaceIds.contains(panelId),
                detectedTerminalType: detectedTerminalTypesByPanel[panelId],
                activityState: resolvedSurfacePanelActivityState(
                    panelId: panelId,
                    hasExactSurfaceNotification: false
                ),
                panelSheetStatusEntered: panelSheetStatusEntered[panelId],
                shellEdgeAt: panelShellEdgeAt[panelId],
                ttyName: panelTTYNames[panelId],
                mailbox: detachMailboxState(surfaceId: panelId)
            )
        } else {
            if panel != nil {
                PanelLineage.shared.panelClosedForGood(panelId)
            }
            if let closedBrowserRestoreSnapshot {
                onClosedBrowserPanel?(closedBrowserRestoreSnapshot)
            }
            if isApplyingSessionSnapshot, let terminal = panel as? TerminalPanel {
                terminal.detachForSessionRestore()
            } else {
                // C11H-24: a panel closed for good ends its hc session; close()
                // itself only detaches.
                if hcExplicitEndSuppressionDepth == 0 {
                    (panel as? TerminalPanel)?.endSession(origin: .panelClose)
                }
                panel?.close()
            }
            // C11-243: the panel is gone for good (detach keeps its id and the stamp).
            PanelSeenTracker.shared.forget(panelId: panelId)
            // C11-397: a detached panel keeps its mailbox counts and model.
            MailboxBadgeStore.shared.forget(panelId: panelId)
        }

        // Resolve any pending pane interactions on this panel with .dismissed so
        // callers waiting on a continuation don't leak. Must precede the panel
        // entry removal so anything observing `panels[panelId]` during the drain
        // still resolves against a consistent view.
        paneInteractionRuntime.clear(panelId: panelId)

        // CMUX-10: clear any persistent-flash timer + manifest entry before
        // removing the panel. Without this, the repeating timer keeps firing
        // and publishes a sidebar flash request for a panel that no longer exists.
        cancelPersistentFlash(panelId: panelId)

        let isMoving = isDetaching && panel != nil
        if isMoving { movingPanelIds.insert(panelId) }
        panels.removeValue(forKey: panelId)
        movingPanelIds.remove(panelId)
        untrackRemoteTerminalSurface(panelId)
        bonsplitTabIdToTabId.removeValue(forKey: bonsplitTabId)
        panelDirectories.removeValue(forKey: panelId)
        panelGitBranches.removeValue(forKey: panelId)
        panelPullRequests.removeValue(forKey: panelId)
        panelTitles.removeValue(forKey: panelId)
        panelCustomTitles.removeValue(forKey: panelId)
        panelCustomColors.removeValue(forKey: panelId)
        pinnedPanelIds.remove(panelId)
        manualUnreadPanelIds.remove(panelId)
        manualUnreadMarkedAt.removeValue(forKey: panelId)
        panelSubscriptions.removeValue(forKey: panelId)
        panelShellActivityStates.removeValue(forKey: panelId)
        panelShellEdgeAt.removeValue(forKey: panelId)
        derivedActivityByPanel.removeValue(forKey: panelId)
        attentionByPanel.removeValue(forKey: panelId)
        delegationOwnerTitlesByPanel.removeValue(forKey: panelId)
        delegationDepthByPanel.removeValue(forKey: panelId)
        coldAgentSurfaceIds.remove(panelId)
        promptCacheExpiredAgentIds.remove(panelId)
        detectedTerminalTypesByPanel.removeValue(forKey: panelId)
        forgetMailboxDoorbell(surfaceId: panelId)
        mailboxStdinState.buffer.removeSurface(panelId)
        panelTTYNames.removeValue(forKey: panelId)
        restoredTerminalScrollbackByPanelId.removeValue(forKey: panelId)
        titleBarCollapsed.removeValue(forKey: panelId)
        titleBarUserCollapsed.remove(panelId)
        sessionPlacements.removeValue(forKey: panelId)
        hcRemoteStatusBindings.removeValue(forKey: panelId)
        hcRemoteStatusFollowers.removeValue(forKey: panelId)
        hcRemoteForeground.removeValue(forKey: panelId)
        hcRemoteAgentOwnsTerminal.removeValue(forKey: panelId)
        hcRemoteMailboxReconnecting.removeValue(forKey: panelId)
        hcLocalOwnershipPendingSince.removeValue(forKey: panelId)
        hcLocalOwnership.forget(panel: panelId)
        mailboxCarriedHolds.removeValue(forKey: panelId)
        mailboxCarriedClaims.removeValue(forKey: panelId)
        hcLocalMailboxStatus.removeValue(forKey: panelId)
        hcRemoteMailboxStatus.removeValue(forKey: panelId)
        hcRemoteMailboxStatusSince.removeValue(forKey: panelId)
        hcRemoteReportedStatus.removeValue(forKey: panelId)
        mailboxJournalTurnOpenSince.removeValue(forKey: panelId)
        mailboxJournalTurnEndedAt.removeValue(forKey: panelId)
        mailboxJournalAskOpen.remove(panelId)
        mailboxWaitByPanel.removeValue(forKey: panelId)
        mailboxTurnUnknownClock.removeValue(forKey: panelId)
        panelSheetStatusEntered.removeValue(forKey: panelId)
        if isMoving {
            PanelAttentionService.shared.detach(workspaceId: id, surfaceId: panelId)
        } else {
            PanelAttentionService.shared.remove(workspaceId: id, surfaceId: panelId)
        }
        PortScanner.shared.unregisterPanel(workspaceId: id, panelId: panelId)
        AgentDetector.shared.unregister(workspaceId: id, panelId: panelId)
        terminalInheritanceFontPointsByPanelId.removeValue(forKey: panelId)
        if lastTerminalConfigInheritancePanelId == panelId {
            lastTerminalConfigInheritancePanelId = nil
        }
        clearRemoteConfigurationIfWorkspaceBecameLocal()
        // Keep the workspace invariant for normal close paths.
        // Detach/move flows intentionally allow a temporary empty workspace so AppDelegate can
        // prune the source workspace/window after the tab is attached elsewhere.
        if panels.isEmpty {
            if isDetaching || isRetiredForWindowClose {
                scheduleTerminalGeometryReconcile()
                return
            }

            let replacement = createReplacementTerminalPanel()
            if let replacementBonsplitTabId = bonsplitTabIdFromTabId(replacement.id),
               let replacementPane = bonsplitController.allPaneIds.first {
                bonsplitController.focusPane(replacementPane)
                bonsplitController.selectTab(replacementBonsplitTabId)
                applyPanelSelection(bonsplitTabId: replacementBonsplitTabId, inPane: replacementPane)
            }
            scheduleTerminalGeometryReconcile()
            scheduleFocusReconcile()
            return
        }

        if let selectBonsplitTabId,
           bonsplitController.allPaneIds.contains(pane),
           bonsplitController.tabs(inPane: pane).contains(where: { $0.id == selectBonsplitTabId }),
           bonsplitController.focusedPaneId == pane {
            // Keep selection/focus convergence in the same close transaction to avoid a transient
            // frame where the pane has no selected content.
            bonsplitController.selectTab(selectBonsplitTabId)
            applyPanelSelection(bonsplitTabId: selectBonsplitTabId, inPane: pane)
        } else if let focusedPane = bonsplitController.focusedPaneId,
                  let focusedBonsplitTabId = bonsplitController.selectedTab(inPane: focusedPane)?.id {
            // When closing the last tab in a pane, Bonsplit may focus a different pane and skip
            // emitting didSelectTab. Re-apply the focused selection so sidebar state stays in sync.
            applyPanelSelection(bonsplitTabId: focusedBonsplitTabId, inPane: focusedPane)
        }

        if bonsplitController.allPaneIds.contains(pane) {
            normalizePinnedPanels(in: pane)
        }
        scheduleTerminalGeometryReconcile()
        if !isDetaching {
            scheduleFocusReconcile()
        }
    }

    func splitTabBar(_ controller: BonsplitController, didSelectTab bonsplitTab: Bonsplit.Tab, inPane pane: PaneID) {
        applyPanelSelection(bonsplitTabId: bonsplitTab.id, inPane: pane)
        PanelRailTipCenter.shared.scheduleRefresh()
    }

    func splitTabBar(_ controller: BonsplitController, didMoveTab bonsplitTab: Bonsplit.Tab, fromPane source: PaneID, toPane destination: PaneID) {
        reconcileClosedAreasAndRepaintDividers(controller)
        AppDelegate.shared?.noteLayoutChanged(source: "panel.move")
#if DEBUG
        let now = ProcessInfo.processInfo.systemUptime
        let sincePrev: String
        if debugLastDidMovePanelTimestamp > 0 {
            sincePrev = String(format: "%.2f", (now - debugLastDidMovePanelTimestamp) * 1000)
        } else {
            sincePrev = "first"
        }
        debugLastDidMovePanelTimestamp = now
        debugDidMovePanelEventCount += 1
        let movedPanelId = tabIdFromBonsplitTabId(bonsplitTab.id)
        let movedPanel = movedPanelId?.uuidString.prefix(5) ?? "unknown"
        let selectedBefore = controller.selectedTab(inPane: destination)
            .map { String(String(describing: $0.id).prefix(5)) } ?? "nil"
        let focusedPaneBefore = controller.focusedPaneId?.id.uuidString.prefix(5) ?? "nil"
        let focusedPanelBefore = focusedPanelId?.uuidString.prefix(5) ?? "nil"
        dlog(
            "split.moveTab idx=\(debugDidMovePanelEventCount) dtSincePrevMs=\(sincePrev) panel=\(movedPanel) " +
            "from=\(source.id.uuidString.prefix(5)) to=\(destination.id.uuidString.prefix(5)) " +
            "sourceTabs=\(controller.tabs(inPane: source).count) destTabs=\(controller.tabs(inPane: destination).count)"
        )
        dlog(
            "split.moveTab.state.before idx=\(debugDidMovePanelEventCount) panel=\(movedPanel) " +
            "destSelected=\(selectedBefore) focusedPane=\(focusedPaneBefore) focusedPanel=\(focusedPanelBefore)"
        )
#endif
        applyPanelSelection(bonsplitTabId: bonsplitTab.id, inPane: destination)
#if DEBUG
        let movedPanelIdAfter = tabIdFromBonsplitTabId(bonsplitTab.id)
#endif
        if let movedPanelId = tabIdFromBonsplitTabId(bonsplitTab.id) {
            scheduleMovedTerminalRefresh(panelId: movedPanelId)
        }
#if DEBUG
        let selectedAfter = controller.selectedTab(inPane: destination)
            .map { String(String(describing: $0.id).prefix(5)) } ?? "nil"
        let focusedPaneAfter = controller.focusedPaneId?.id.uuidString.prefix(5) ?? "nil"
        let focusedPanelAfter = focusedPanelId?.uuidString.prefix(5) ?? "nil"
        let movedPanelFocused = (movedPanelIdAfter != nil && movedPanelIdAfter == focusedPanelId) ? 1 : 0
        dlog(
            "split.moveTab.state.after idx=\(debugDidMovePanelEventCount) panel=\(movedPanel) " +
            "destSelected=\(selectedAfter) focusedPane=\(focusedPaneAfter) focusedPanel=\(focusedPanelAfter) " +
            "movedFocused=\(movedPanelFocused)"
        )
#endif
        normalizePinnedPanels(in: source)
        normalizePinnedPanels(in: destination)
        scheduleTerminalGeometryReconcile()
        if !isDetachingCloseTransaction {
            scheduleFocusReconcile()
        }
    }

    func splitTabBar(_ controller: BonsplitController, didFocusPane pane: PaneID) {
        PanelRailTipCenter.shared.scheduleRefresh()
        // When a pane is focused, focus its selected tab's panel
        guard let bonsplitTab = controller.selectedTab(inPane: pane) else { return }
#if DEBUG
        FocusLogStore.shared.append(
            "Workspace.didFocusPane paneId=\(pane.id.uuidString) tabId=\(bonsplitTab.id) focusedPane=\(controller.focusedPaneId?.id.uuidString ?? "nil")"
        )
#endif
        applyPanelSelection(bonsplitTabId: bonsplitTab.id, inPane: pane)

        // Apply window background for terminal
        if let panelId = tabIdFromBonsplitTabId(bonsplitTab.id),
           let terminalPanel = panels[panelId] as? TerminalPanel {
            terminalPanel.applyWindowBackgroundIfActive()
        }
    }

    func splitTabBar(_ controller: BonsplitController, didClosePane paneId: PaneID) {
        reconcileClosedAreasAndRepaintDividers(controller)
        PanelRailTipCenter.shared.notePaneClosed(workspace: self, paneId: paneId)
        // The pane is gone — drop any pending pane-scoped overlay (e.g. a stale
        // pane-close confirmation that survived the close path) so its
        // continuation resolves with .dismissed instead of leaking.
        areaCloseInteractionRuntime.clear(panelId: paneId.id)
        // Authoritative anchor cleanup for the close-pane overlay. AnchorView
        // dismantleNSView deliberately does NOT remove the anchor (SwiftUI
        // dismantles transient AnchorViews during sibling re-layout, and
        // removing on every dismantle orphans surviving panes). This is the
        // one place where we know the pane is actually gone.
        areaCloseOverlayController.removeAnchor(paneIdentity: paneId.id)
        // After Bonsplit removes a pane, surviving siblings get reflowed into
        // their new positions but the existing reportFrame paths (SwiftUI
        // updateNSView, AppKit viewDidMoveToWindow) all fire DURING the
        // reflow and capture transient/half-applied coordinates. Without
        // this nudge the controller's anchors map stays stale and the
        // confirmation overlay mounts at the wrong pane position. Triggers
        // twice (next tick + ~60ms) to cover multi-pass layouts.
        areaCloseOverlayController.refreshAllAnchorsAfterReflow()

        let closedPanelIds = pendingAreaClosePanelIds.removeValue(forKey: paneId.id) ?? []
        let shouldScheduleFocusReconcile = !isDetachingCloseTransaction

        if !closedPanelIds.isEmpty {
            let lineageClosedPanelIds = isDetachingCloseTransaction
                ? Set<UUID>()
                : Set(closedPanelIds.filter { panels[$0] != nil })
            PanelLineage.shared.captureFinalIdentity(lineageClosedPanelIds, in: self)
            for panelId in closedPanelIds {
                // Dismiss any pending pane interactions on this panel before
                // tearing it down so withCheckedContinuation callers resume
                // with .dismissed. Matches the cleanup invariant in
                // teardownAllPanels (synthesis-standard §1.1).
                paneInteractionRuntime.clear(panelId: panelId)
                // CMUX-10: drop any persistent-flash timer + manifest entry
                // before the panel disappears. Same invariant as the
                // single-panel close path above.
                cancelPersistentFlash(panelId: panelId)
                // C11H-24: an area closed for good ends its hc sessions.
                if !isDetachingCloseTransaction, !isApplyingSessionSnapshot, hcExplicitEndSuppressionDepth == 0 {
                    (panels[panelId] as? TerminalPanel)?.endSession(origin: .areaClose)
                }
                panels[panelId]?.close()
                panels.removeValue(forKey: panelId)
                // C11-243: pane closed for good; a detaching transaction keeps ids.
                if !isDetachingCloseTransaction {
                    PanelSeenTracker.shared.forget(panelId: panelId)
                    MailboxBadgeStore.shared.forget(panelId: panelId)
                }
                untrackRemoteTerminalSurface(panelId)
                panelDirectories.removeValue(forKey: panelId)
                panelGitBranches.removeValue(forKey: panelId)
                panelPullRequests.removeValue(forKey: panelId)
                panelTitles.removeValue(forKey: panelId)
                panelCustomTitles.removeValue(forKey: panelId)
                panelCustomColors.removeValue(forKey: panelId)
                pinnedPanelIds.remove(panelId)
                manualUnreadPanelIds.remove(panelId)
                panelSubscriptions.removeValue(forKey: panelId)
                panelShellActivityStates.removeValue(forKey: panelId)
                panelShellEdgeAt.removeValue(forKey: panelId)
                derivedActivityByPanel.removeValue(forKey: panelId)
                coldAgentSurfaceIds.remove(panelId)
                promptCacheExpiredAgentIds.remove(panelId)
                detectedTerminalTypesByPanel.removeValue(forKey: panelId)
                forgetMailboxDoorbell(surfaceId: panelId)
                mailboxStdinState.buffer.removeSurface(panelId)
                panelTTYNames.removeValue(forKey: panelId)
                panelListeningPorts.removeValue(forKey: panelId)
                restoredTerminalScrollbackByPanelId.removeValue(forKey: panelId)
                PortScanner.shared.unregisterPanel(workspaceId: id, panelId: panelId)
            AgentDetector.shared.unregister(workspaceId: id, panelId: panelId)
            }
            PanelLineage.shared.panelsClosedForGood(
                lineageClosedPanelIds,
                isDetaching: isDetachingCloseTransaction
            )

            let closedSet = Set(closedPanelIds)
            bonsplitTabIdToTabId = bonsplitTabIdToTabId.filter { !closedSet.contains($0.value) }
            recomputeListeningPorts()
            clearRemoteConfigurationIfWorkspaceBecameLocal()

            if let focusedPane = bonsplitController.focusedPaneId,
               let focusedBonsplitTabId = bonsplitController.selectedTab(inPane: focusedPane)?.id {
                applyPanelSelection(bonsplitTabId: focusedBonsplitTabId, inPane: focusedPane)
            } else if shouldScheduleFocusReconcile {
                scheduleFocusReconcile()
            }
        }

        scheduleTerminalGeometryReconcile()
        if shouldScheduleFocusReconcile {
            scheduleFocusReconcile()
        }
    }

    /// C11H-391 (Astra 2 on #382): bonsplit's own splits open a terminal where
    /// the split area's selected terminal runs (`didSplitPane`): the panel
    /// bar's split buttons, and a move of an area's only panel to its own
    /// edge, whose emptied side c11 refills. When that terminal's machine's
    /// routed link is unusable, the split is refused here, before bonsplit
    /// makes the area, so no blank panel is left; it beeps, as the machine
    /// picker does, and `lastHCRemoteRefusal` says why. A move (c11's own,
    /// `movingTabIntoSplit`, or bonsplit's drag of a panel to an area's edge,
    /// `controller.splitMovingTab`) creates nothing unless it empties that
    /// area, and is refused only then (C11H-396). c11's programmatic splits
    /// decide in `newTerminalSplit`.
    func splitTabBar(_ controller: BonsplitController, shouldSplitPane pane: PaneID, orientation: SplitOrientation) -> Bool {
        guard !isProgrammaticSplit else { return true }
        lastHCRemoteRefusal = nil
        let source: UUID?
        if let moving = splitMoveTab ?? controller.splitMovingTab {
            let tabs = controller.tabs(inPane: pane)
            guard tabs.count == 1, tabs.first?.id == moving else { return true }
            source = tabIdFromBonsplitTabId(moving)
        } else {
            source = controller.selectedTab(inPane: pane).flatMap { tabIdFromBonsplitTabId($0.id) }
        }
        lastHCRemoteRefusal = hcSplitRefusal(from: source)
        guard lastHCRemoteRefusal == nil else {
            tellOperatorWhyHCRefused(from: source)
            return false
        }
        return true
    }

    /// C11H-391: c11's own move of `tab` into a split of `pane`, marked as a
    /// move for `shouldSplitPane`. Nil when bonsplit refused the split.
    func movingTabIntoSplit(_ pane: PaneID?, orientation: SplitOrientation, tab: TabID, insertFirst: Bool) -> PaneID? {
        let previous = splitMoveTab
        lastHCRemoteRefusal = nil
        splitMoveTab = tab
        defer { splitMoveTab = previous }
        return bonsplitController.splitPane(pane, orientation: orientation, movingTab: tab, insertFirst: insertFirst)
    }

    func splitTabBar(_ controller: BonsplitController, shouldClosePane pane: PaneID) -> Bool {
        // Check if any panel in this pane needs close confirmation
        let bonsplitTabs = controller.tabs(inPane: pane)
        for bonsplitTab in bonsplitTabs {
            if forceCloseBonsplitTabIds.contains(bonsplitTab.id) { continue }
            if let panelId = tabIdFromBonsplitTabId(bonsplitTab.id),
               let terminalPanel = terminalPanel(for: panelId),
               panelNeedsConfirmClose(panelId: panelId, fallbackNeedsConfirmClose: terminalPanel.needsConfirmClose()) {
                pendingAreaClosePanelIds.removeValue(forKey: pane.id)
                return false
            }
        }
        pendingAreaClosePanelIds[pane.id] = bonsplitTabs.compactMap { tabIdFromBonsplitTabId($0.id) }
        return true
    }

    func splitTabBar(_ controller: BonsplitController, didSplitPane originalPane: PaneID, newPane: PaneID, orientation: SplitOrientation) {
        _ = TerminalController.shared.v2EnsureHandleRef(kind: .pane, uuid: newPane.id)
        journalAreaSplitAndRepaintDividers(controller, originalPane: originalPane, newPane: newPane, orientation: orientation)
#if DEBUG
        let panelKindForBonsplitTab: (TabID) -> String = { bonsplitTabId in
            guard let panelId = self.tabIdFromBonsplitTabId(bonsplitTabId),
                  let panel = self.panels[panelId] else { return "placeholder" }
            if panel is TerminalPanel { return "terminal" }
            if panel is BrowserPanel { return "browser" }
            return String(describing: type(of: panel))
        }
        let paneKindSummary: (PaneID) -> String = { paneId in
            let bonsplitTabs = controller.tabs(inPane: paneId)
            guard !bonsplitTabs.isEmpty else { return "-" }
            return bonsplitTabs.map { bonsplitTab in
                String(panelKindForBonsplitTab(bonsplitTab.id).prefix(1))
            }.joined(separator: ",")
        }
        let originalSelectedKind = controller.selectedTab(inPane: originalPane).map { panelKindForBonsplitTab($0.id) } ?? "none"
        let newSelectedKind = controller.selectedTab(inPane: newPane).map { panelKindForBonsplitTab($0.id) } ?? "none"
        dlog(
            "split.didSplit original=\(originalPane.id.uuidString.prefix(5)) new=\(newPane.id.uuidString.prefix(5)) " +
            "orientation=\(orientation) programmatic=\(isProgrammaticSplit ? 1 : 0) " +
            "originalTabs=\(controller.tabs(inPane: originalPane).count) newTabs=\(controller.tabs(inPane: newPane).count) " +
            "originalSelected=\(originalSelectedKind) newSelected=\(newSelectedKind) " +
            "originalKinds=[\(paneKindSummary(originalPane))] newKinds=[\(paneKindSummary(newPane))]"
        )
#endif
        let rearmBrowserPortalHostReplacement: (PaneID, String) -> Void = { paneId, reason in
            for bonsplitTab in controller.tabs(inPane: paneId) {
                guard let panelId = self.tabIdFromBonsplitTabId(bonsplitTab.id),
                      let browserPanel = self.browserPanel(for: panelId) else {
                    continue
                }
                browserPanel.preparePortalHostReplacementForNextDistinctClaim(
                    inPane: paneId,
                    reason: reason
                )
            }
        }
        rearmBrowserPortalHostReplacement(originalPane, "workspace.didSplit.original")
        rearmBrowserPortalHostReplacement(newPane, "workspace.didSplit.new")

        // Only auto-create a terminal if the split came from bonsplit UI.
        // Programmatic splits via newTerminalSplit() set isProgrammaticSplit and handle their own panels.
        guard !isProgrammaticSplit else {
            normalizePinnedPanels(in: originalPane)
            normalizePinnedPanels(in: newPane)
            scheduleTerminalGeometryReconcile()
            return
        }

        // If the new pane already has a tab, this split moved an existing tab (drag-to-split).
        //
        // In the "drag the only tab to split edge" case, bonsplit inserts a placeholder "Empty"
        // tab in the source pane to avoid leaving it tabless. In cmux, this is undesirable:
        // it creates a pane with no real surfaces and leaves an "Empty" tab in the tab bar.
        //
        // Replace placeholder-only source panes with a real terminal surface, then drop the
        // placeholder tabs so the UI stays consistent and pane lists don't contain empties.
        if !controller.tabs(inPane: newPane).isEmpty {
            let originalBonsplitTabs = controller.tabs(inPane: originalPane)
            let hasRealSurface = originalBonsplitTabs.contains { tabIdFromBonsplitTabId($0.id) != nil }
#if DEBUG
            dlog(
                "split.didSplit.drag original=\(originalPane.id.uuidString.prefix(5)) " +
                "new=\(newPane.id.uuidString.prefix(5)) originalTabs=\(originalBonsplitTabs.count) " +
                "newTabs=\(controller.tabs(inPane: newPane).count) hasRealSurface=\(hasRealSurface ? 1 : 0) " +
                "originalKinds=[\(paneKindSummary(originalPane))] newKinds=[\(paneKindSummary(newPane))]"
            )
#endif
            if !hasRealSurface {
                let placeholderBonsplitTabs = originalBonsplitTabs.filter { tabIdFromBonsplitTabId($0.id) == nil }
                // Ticket 12: the refilled pane runs where the moved terminal does.
                let movedRemoteTarget = hcSplitTarget(
                    from: controller.selectedTab(inPane: newPane).flatMap { tabIdFromBonsplitTabId($0.id) })
#if DEBUG
                dlog(
                    "split.placeholderRepair pane=\(originalPane.id.uuidString.prefix(5)) " +
                    "action=reusePlaceholder placeholderCount=\(placeholderBonsplitTabs.count)"
                )
#endif
                if let replacementBonsplitTab = placeholderBonsplitTabs.first {
                    // Keep the existing placeholder tab identity and replace only the panel mapping.
                    // This avoids an extra create+close tab churn that can transiently render an
                    // empty pane during drag-to-split of a single-tab pane.
                    let workingDirectory = movedRemoteTarget != nil ? nil : newSurfaceWorkingDirectory(
                        explicit: nil,
                        sourcePanelId: terminalPanelForConfigInheritance(inPane: originalPane)?.id
                    ).path
                    let inheritedConfig = inheritedTerminalConfig(inPane: originalPane)

                    let replacementPanel = TerminalPanel(
                        workspaceId: id,
                        context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
                        configTemplate: inheritedConfig,
                        workingDirectory: workingDirectory,
                        remoteTarget: movedRemoteTarget
                    )
                    panels[replacementPanel.id] = replacementPanel
                    panelTitles[replacementPanel.id] = replacementPanel.displayTitle
                    followHCRemoteStatus(replacementPanel)
                    seedTerminalInheritanceFontPoints(panelId: replacementPanel.id, configTemplate: inheritedConfig)
                    bonsplitTabIdToTabId[replacementBonsplitTab.id] = replacementPanel.id

                    bonsplitController.updateTab(
                        replacementBonsplitTab.id,
                        title: TitleFormatting.sidebarLabel(from: replacementPanel.displayTitle),
                        icon: .some(replacementPanel.displayIcon),
                        iconImageData: .some(nil),
                        kind: .some(PanelKind.terminal),
                        hasCustomTitle: false,
                        isDirty: replacementPanel.isDirty,
                        showsNotificationBadge: false,
                        isLoading: false,
                        isPinned: false
                    )

                    for extraPlaceholder in placeholderBonsplitTabs.dropFirst() {
                        bonsplitController.closeTab(extraPlaceholder.id)
                    }
                } else {
#if DEBUG
                    dlog(
                        "split.placeholderRepair pane=\(originalPane.id.uuidString.prefix(5)) " +
                        "fallback=createTerminalAndDropPlaceholders"
                    )
#endif
                    _ = newTerminalSurface(inPane: originalPane, focus: false,
                                           machine: movedRemoteTarget.map { .restored($0) } ?? .local)
                    for bonsplitTab in controller.tabs(inPane: originalPane) {
                        if tabIdFromBonsplitTabId(bonsplitTab.id) == nil {
                            bonsplitController.closeTab(bonsplitTab.id)
                        }
                    }
                }
            }
            normalizePinnedPanels(in: originalPane)
            normalizePinnedPanels(in: newPane)
            scheduleTerminalGeometryReconcile()
            return
        }

        // Mirror Cmd+D behavior: split buttons should always seed a terminal in the new pane.
        // When the focused source is a browser, inherit terminal config from nearby terminals
        // (or fall back to defaults) instead of leaving an empty selector pane.
        let sourceBonsplitTabId = controller.selectedTab(inPane: originalPane)?.id
        let sourcePanelId = sourceBonsplitTabId.flatMap { tabIdFromBonsplitTabId($0) }

#if DEBUG
        dlog(
            "split.didSplit.autoCreate pane=\(newPane.id.uuidString.prefix(5)) " +
            "fromPane=\(originalPane.id.uuidString.prefix(5)) sourcePanel=\(sourcePanelId.map { String($0.uuidString.prefix(5)) } ?? "none")"
        )
#endif

        // Ticket 12: a panel-bar split of a terminal on another machine runs
        // there, in that terminal's current folder (as Cmd+D does).
        let remoteTarget = hcSplitTarget(from: sourcePanelId)
        let workingDirectory = remoteTarget != nil ? nil
            : newSurfaceWorkingDirectory(explicit: nil, sourcePanelId: sourcePanelId).path
        let inheritedConfig = inheritedTerminalConfig(
            preferredPanelId: sourcePanelId,
            inPane: originalPane
        )

        let newPanel = TerminalPanel(
            workspaceId: id,
            context: GHOSTTY_SURFACE_CONTEXT_SPLIT,
            configTemplate: inheritedConfig,
            workingDirectory: workingDirectory,
            remoteTarget: remoteTarget
        )
        panels[newPanel.id] = newPanel
        panelTitles[newPanel.id] = newPanel.displayTitle
        followHCRemoteStatus(newPanel)
        seedTerminalInheritanceFontPoints(panelId: newPanel.id, configTemplate: inheritedConfig)

        guard let newBonsplitTabId = bonsplitController.createTab(
            title: TitleFormatting.sidebarLabel(from: newPanel.displayTitle),
            icon: newPanel.displayIcon,
            kind: PanelKind.terminal,
            isDirty: newPanel.isDirty,
            isPinned: false,
            displayOrdinal: TerminalController.shared.surfaceOrdinal(forSurfaceUUID: newPanel.id),
            inPane: newPane
        ) else {
            panels.removeValue(forKey: newPanel.id)
            panelTitles.removeValue(forKey: newPanel.id)
            terminalInheritanceFontPointsByPanelId.removeValue(forKey: newPanel.id)
            return
        }

        bonsplitTabIdToTabId[newBonsplitTabId] = newPanel.id
        normalizePinnedPanels(in: newPane)
#if DEBUG
        dlog(
            "split.didSplit.autoCreate.done pane=\(newPane.id.uuidString.prefix(5)) " +
            "panel=\(newPanel.id.uuidString.prefix(5))"
        )
#endif

        // `createTab` selects the new tab but does not emit didSelectTab; schedule an explicit
        // selection so our focus/unfocus logic runs after this delegate callback returns.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.bonsplitController.focusedPaneId == newPane {
                self.bonsplitController.selectTab(newBonsplitTabId)
            }
            self.scheduleTerminalGeometryReconcile()
            self.scheduleFocusReconcile()
        }
    }

    func splitTabBar(_ controller: BonsplitController, didRequestNewTab kind: String, inPane pane: PaneID) {
        let originScope = PanelLineage.shared.enterOrigin(.operator)
        defer { PanelLineage.shared.exitOrigin(originScope) }
        // An explicit tab-bar spawn click ("A"/terminal/browser/markdown/"+") is an
        // unambiguous "open a new surface here and let me use it" gesture, so the new
        // surface must take focus immediately. Focus the clicked pane first — mirroring
        // how tapping a tab focuses its pane — so the surface creators (which default
        // `focus` to `focusedPaneId == pane`) reliably focus + select what they create.
        // Without this, clicking a spawn button in a pane that was NOT the focused pane
        // created the surface but left focus on the other pane, so the view never
        // switched to the new tab.
        bonsplitController.focusPane(pane)
        switch kind {
        case "terminal":
            // C11H-138: an operator click asks which machine when another is linked.
            MachinePicker.ask(.terminal) { [weak self] request in
                _ = self?.newTerminalSurface(inPane: pane, machine: request)
            }
        case "browser":
            // Defense in depth: the spawn button is already hidden when the
            // internal browser is disabled, but no-op safely if the request
            // reaches us anyway.
            guard PanelTypeAvailability.isEnabled(.browser) else { return }
            _ = newBrowserSurface(inPane: pane)
        case "markdown":
            guard PanelTypeAvailability.isEnabled(.markdown) else { return }
            _ = newMarkdownPanel(inPane: pane)
        case "agent":
            launchDefaultAgentFromPanelBar(inPane: pane)
        case "newTab":
            createNewPanelOfFocusedKind(inPane: pane)
        default:
            _ = newTerminalSurface(inPane: pane)
        }
    }

    /// Why a UI-initiated agent launch declined (C11-203 A1). Every non-launch
    /// return from `attemptAgentSurfaceLaunch` names itself, so no operator
    /// gesture can end in a silent no-op — the defect class the dead A button
    /// belonged to. Modeled on `AppDelegate.SavedConfigLaunchResult`, which the
    /// editor sheet already renders honestly.
    enum AgentLaunchDecline: Equatable, Error {
        /// The resolved shell command was empty: a `custom` harness with no
        /// command of its own, or a harness whose Settings command was blanked.
        case emptyCommand(harness: String)
        /// `newTerminalSurface` refused to create the surface.
        case surfaceCreationFailed
        /// An explicit recipe the overlay resolver could not materialize (an
        /// unknown harness in a hand-edited `agent-configs.json`).
        case unresolvableRecipe(harness: String)
        /// C11H-138: the machine the launch asked for has no link up.
        case machineUnavailable(String)
        /// C11H-391 (NB3): the link a new terminal there would use is one c11
        /// won't use (a c11h-era link with no usable link of the same name).
        case machineLinkUnusable(String)

        /// One operator-facing sentence: what happened, and the next move.
        var message: String {
            switch self {
            case .emptyCommand(let harness):
                return String(
                    format: String(
                        localized: "agentLaunch.decline.emptyCommand",
                        defaultValue: "This config resolves to an empty command (%@) — set a launch command for it under Edit Launch Agents."
                    ),
                    harness
                )
            case .surfaceCreationFailed:
                return String(
                    localized: "agentLaunch.decline.surfaceFailed",
                    defaultValue: "Couldn't open a terminal panel for the agent — try again, or use a different area."
                )
            case .unresolvableRecipe(let harness):
                return String(
                    format: String(
                        localized: "agentLaunch.decline.unresolvableRecipe",
                        defaultValue: "c11 doesn't know the harness '%@' this config names — pick a known harness under Edit Launch Agents."
                    ),
                    harness
                )
            case .machineUnavailable(let machine):
                return String(
                    format: String(
                        localized: "agentLaunch.decline.machineUnavailable",
                        defaultValue: "%@ isn't connected right now, so the agent wasn't started there. Wait for its link, or launch on another machine."
                    ),
                    MachineRoster.shared.entry(id: machine)?.name ?? HCMachineTarget.displayName(machine)
                )
            case .machineLinkUnusable(let machine):
                return HCMachineTargetError.linkUnusable(machine).message
            }
        }
    }

    /// The outcome of an agent-surface launch attempt (C11-203 A1).
    enum AgentPanelLaunchOutcome: Equatable {
        case launched
        case declined(AgentLaunchDecline)

        var didLaunch: Bool { self == .launched }
        /// The decline reason, or `nil` when the launch happened.
        var decline: AgentLaunchDecline? {
            if case .declined(let reason) = self { return reason }
            return nil
        }
    }

    /// Launch an agent surface. Returns `true` when a launch was actually
    /// performed; `false` when it declined. Callers that can show the operator
    /// *why* should use `attemptAgentSurfaceLaunch` instead — this boolean
    /// wrapper exists for the paths (socket `agent.launch`, the CLI's
    /// new-surface path) that already report their own errors.
    @discardableResult
    func launchAgentSurface(inPane pane: PaneID, explicitAgent: AgentType? = nil, explicitConfig: SavedAgentConfig? = nil, workingDirectory: String? = nil, source: AgentLaunchSource = .aButton) -> Bool {
        attemptAgentPanelLaunch(
            inPane: pane,
            explicitAgent: explicitAgent,
            explicitConfig: explicitConfig,
            workingDirectory: workingDirectory,
            source: source,
            // C11H-138: reached only from the socket (`default-agent launch`);
            // agents go to another machine only when they ask (`--on`), never
            // because the operator's pinned default names one.
            machine: .local
        ).didLaunch
    }

    /// Create a new terminal and immediately send the configured agent launch
    /// command, reporting the decline reason when it doesn't happen (C11-203
    /// A1). Uses the same "queue sendText before ready, flush on ready" pattern
    /// as the welcome workspace. Every UI gesture routes through here so it can
    /// surface a reason instead of dying in a guard.
    ///
    /// `explicitAgent` lets the caller override the configured default —
    /// used by the right-click menu's "launch this one now" affordance and
    /// the `c11 default-agent launch --agent <type>` socket command.
    /// `explicitConfig` (C11-181) launches a *specific* saved config now — the
    /// A-button picker's "row click = launch". When set it takes precedence over
    /// `effectiveDefault()`; when both it and `explicitAgent` are nil the plain
    /// left-click path (launch `effectiveDefault()`) is unchanged.
    /// - Parameter workingDirectory: explicit cwd (`default-agent launch --cwd`).
    ///   Nil takes the workspace's new-surface rule: root, then the pane's
    ///   terminal, then home. The same path drives the project-config lookup
    ///   and the new shell, so they cannot disagree.
    /// - Parameter source: launch-stats provenance (C11-178). Defaults to
    ///   `.aButton` (the real UI spawn button); the CLI `default-agent launch`
    ///   new-surface path passes `.launchAgent` so button-clicks and CLI launches
    ///   are honestly distinguished in the stats rail.
    func attemptAgentPanelLaunch(
        inPane pane: PaneID,
        explicitAgent: AgentType? = nil,
        explicitConfig: SavedAgentConfig? = nil,
        workingDirectory: String? = nil,
        source: AgentLaunchSource = .aButton,
        machine: HCMachineRequest? = nil
    ) -> AgentPanelLaunchOutcome {
        let launchCwd = agentLaunchWorkingDirectory(inPane: pane, explicit: workingDirectory)
        let userDefault = DefaultAgentConfigStore.shared.current
        let projectConfig = DefaultAgentProjectConfig.find(from: launchCwd)

        // A plain left-click (no explicit agent) launches the saved-config
        // library's `effectiveDefault()` through the overlay resolver (C11-179).
        // An explicit agent (right-click "launch this kind" / socket) stays on
        // the raw-harness path. A custom-harness overlay the resolver can't
        // materialize falls back to the raw-harness default (design §5.6).
        let agent: AgentType
        let launch: ResolvedAgentLaunch
        let resolvedModel: String
        let resolvedEffort: String
        let resolvedSystemPromptMode: String?
        let savedConfigId: String?

        // A caller-chosen config (Settings "Save & Launch", C11-182; or the
        // C11-181 A-button picker) launches exactly that recipe. Otherwise a plain
        // left-click consults the saved-config library's `effectiveDefault()`; an
        // explicit agent keeps `nil` here and takes the raw-harness path below.
        let overlaySaved: SavedAgentConfig?
        if let explicitConfig {
            overlaySaved = explicitConfig
        } else if explicitAgent == nil {
            overlaySaved = AgentConfigLibraryStore.shared.effectiveDefault()
        } else {
            overlaySaved = nil
        }
        if let saved = overlaySaved,
           let overlay = DefaultAgentResolver.resolveOverlay(
               savedConfig: saved,
               userDefault: userDefault,
               projectConfig: projectConfig
           ) {
            agent = overlay.agent
            launch = overlay.launch
            resolvedModel = overlay.mergedConfig.model.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedEffort = overlay.mergedConfig.effort.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedSystemPromptMode = overlay.mergedConfig.systemPrompt?.mode.rawValue
            savedConfigId = saved.id.isEmpty ? nil : saved.id
        } else if let explicitConfig {
            // A caller asked to launch a specific recipe that the resolver could
            // not materialize (unknown harness in a hand-edited agent-configs.json).
            // Decline rather than silently launching the default agent instead.
            return .declined(.unresolvableRecipe(harness: explicitConfig.config.harness))
        } else {
            let resolved = DefaultAgentResolver.resolve(
                explicitAgent: explicitAgent,
                userDefault: userDefault,
                projectConfig: projectConfig
            )
            agent = resolved.agent
            launch = resolved.launch
            let cfg = DefaultAgentResolver.agentConfig(for: agent, userDefault: userDefault, projectConfig: projectConfig)
            resolvedModel = cfg.model.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedEffort = cfg.effort.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedSystemPromptMode = cfg.systemPrompt?.mode.rawValue
            savedConfigId = nil
        }

        guard !launch.command.isEmpty else {
            return .declined(.emptyCommand(harness: agent.rawValue))
        }
        // C11H-138: the operator's choice, else the saved config's machine,
        // else this Mac. A remote launch starts in that machine's own folder.
        let target: HCMachineRequest
        switch Self.agentLaunchMachine(requested: machine, saved: overlaySaved?.machine,
                                       machines: MachinePicker.liveMachines(), unusable: MachinePicker.liveUnusable()) {
        case .success(let request): target = request
        case .failure(let decline): return .declined(decline)
        }
        let isRemote: Bool
        if case .on = target { isRemote = true } else { isRemote = false }
        guard let panel = newTerminalSurface(
            inPane: pane,
            workingDirectory: isRemote ? nil : launchCwd,
            startupEnvironment: launch.envOverrides,
            machine: target
        ) else {
            return .declined(.surfaceCreationFailed)
        }
        // By default no orientation prompt is baked (see `c11OrientPrompt`),
        // so the agent boots straight to ready with no dead-time. c11 stamps
        // the identity the sidebar needs itself — no agent round-trip: the
        // type comes from `AgentDetector`, and we stamp the overlay-resolved
        // model plus a placeholder title here. An operator who configured a
        // launch prompt is staged off-main below and delivered using the
        // harness's declared prompt-delivery mode; the workspace mission is
        // read off-main there too, and reaches the agent only as C11_MISSION_FILE.
        stampLaunchIdentity(surfaceId: panel.id, resolvedModel: resolvedModel)
        let missionRoot = self.missionRoot
        panel.submitConfiguredAgentLaunch(agent: agent, launch: launch, missionRoot: missionRoot) { [weak self, weak panel] in
            guard let self, let panel else { return false }
            return self.terminalPanel(for: panel.id) === panel
                && self.missionRoot == missionRoot
                && self.bonsplitController.allPaneIds.contains(pane)
        }
        watchAgentLaunch(panel: panel, kind: agent.rawValue, launchLine: launch.command,
                         hasPrompt: !launch.initialPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                         localFolder: isRemote ? nil : launchCwd)
        // C11-178 rail-1: record the launch off the critical path, now with the
        // overlay-resolved axes + `config_id` + system-prompt mode (C11-179).
        recordAgentLaunchStats(
            harness: agent.rawValue,
            model: resolvedModel,
            effort: resolvedEffort,
            systemPromptMode: resolvedSystemPromptMode,
            configId: savedConfigId,
            source: source
        )
        // C11-179 (R2): keep `recent` in `agent-configs.json` current for
        // A-button-lineage launches. Durable telemetry only since C11-203 B2 —
        // nothing resolves through it — but it is still the record `c11 config
        // recent` / `--pin-current` read. Off-main, best-effort.
        recordOverlayRecent(
            harness: agent.rawValue,
            model: resolvedModel,
            effort: resolvedEffort,
            configId: savedConfigId
        )
        // The tooltip carries the resolved default (§5.3 v1). Cheap:
        // `refreshSplitButtonTooltips` diffs and no-ops when unchanged.
        refreshSplitButtonTooltips()
        return .launched
    }

    /// Pathfinder (2026-11-03): watch a just-launched agent panel for a start
    /// that failed on screen, and say so on the panel (`AgentLaunchWatcher`).
    func watchAgentLaunch(panel: TerminalPanel, kind: String, launchLine: String, hasPrompt: Bool, localFolder: String?) {
        let remote = panel.hcRemoteTarget
        // A remote launch names only an explicit folder; otherwise the watch asks
        // hc where the agent is when it needs to say (the hinted folder may
        // have fallen back to home there).
        let folder = remote != nil
            ? remote?.cwd
            : localFolder.map { AgentLaunchWatch.abbreviate($0, home: FileManager.default.homeDirectoryForCurrentUser.path) }
        AgentLaunchWatcher.shared.start(AgentLaunchWatcher.Launch(
            workspaceId: id, panelId: panel.id, kind: kind,
            agentName: AgentType(rawValue: kind)?.displayName ?? kind,
            binary: AgentLaunchWatch.binary(ofLaunchLine: launchLine),
            hasPrompt: hasPrompt, machine: remote?.machine, folder: folder))
    }

    /// C11H-138: where an agent launch goes. An explicit request wins, then a
    /// saved config's machine (`local` is this Mac), then this Mac. A named
    /// machine must have its link up; its name is matched to hc's, ignoring case.
    nonisolated static func agentLaunchMachine(
        requested: HCMachineRequest?,
        saved: String?,
        machines: [String: Bool],
        unusable: Set<String> = []
    ) -> Result<HCMachineRequest, AgentLaunchDecline> {
        let wanted: String
        if let requested {
            guard case .on(let name) = requested else { return .success(requested) }
            wanted = name
        } else if let saved, saved != SavedAgentConfig.localMachine {
            wanted = saved
        } else {
            return .success(.local)
        }
        let name = machines.keys.first { $0 == wanted }
            ?? machines.keys.first { $0.caseInsensitiveCompare(wanted) == .orderedSame }
        // C11H-391 (NB3): `machines` and `unusable` are routed (usable wins), so
        // a saved config on a machine c11 relinked opens through c11's link.
        if let name, unusable.contains(name) { return .failure(.machineLinkUnusable(name)) }
        guard let name, machines[name] == true else { return .failure(.machineUnavailable(wanted)) }
        return .success(.on(name))
    }

    /// C11H-138: an operator's agent launch (A button, agent picker, Save &
    /// Launch). A config saved with a machine goes there; otherwise the machine
    /// picker asks when another machine is linked. Escape launches nothing.
    func launchAgentAskingMachine(
        inPane pane: PaneID,
        config: SavedAgentConfig?,
        window: NSWindow?,
        anchoringTo anchorScreenRect: NSRect? = nil,
        source: AgentLaunchSource = .aButton,
        completion: @escaping (AgentPanelLaunchOutcome) -> Void = { _ in }
    ) {
        let effective = config ?? AgentConfigLibraryStore.shared.effectiveDefault()
        if effective.machine != nil {
            // Every caller is an operator gesture (C11H-260), as with the picker.
            let outcome = PanelLineage.shared.withOrigin(.operator) {
                attemptAgentPanelLaunch(inPane: pane, explicitConfig: config, source: source)
            }
            completion(outcome)
            return
        }
        let name = effective.name
        MachinePicker.ask(.agent(name: name), in: window ?? NSApp.keyWindow ?? NSApp.mainWindow,
                          anchoringTo: anchorScreenRect) { [weak self] request in
            guard let self else { return }
            completion(self.attemptAgentPanelLaunch(inPane: pane, explicitConfig: config, source: source, machine: request))
        }
    }

    /// C11-178/179: emit a rail-1 launch-stats record for an A-button-lineage
    /// launch, carrying the overlay-resolved axes. Dispatched to a utility queue
    /// so no disk touches the launch path. `nil` store (state dir unavailable)
    /// is a silent no-op.
    private func recordAgentLaunchStats(
        harness: String,
        model: String,
        effort: String,
        systemPromptMode: String?,
        configId: String?,
        source: AgentLaunchSource
    ) {
        guard let store = AgentLaunchStatsStore.shared else { return }
        let resolved = ResolvedLaunch(
            harness: harness,
            model: model,
            effort: effort,
            systemPromptMode: systemPromptMode,
            configId: configId
        )
        DispatchQueue.global(qos: .utility).async {
            store.recordLaunch(resolved, source: source)
        }
    }

    /// C11-179 (R2): persist the observed launch as `recent` in
    /// `agent-configs.json`. Off-main, best-effort — a telemetry hiccup never
    /// fails a launch. Empty `harness` is a no-op guard.
    private func recordOverlayRecent(
        harness: String,
        model: String,
        effort: String,
        configId: String?
    ) {
        guard !harness.isEmpty else { return }
        let recent = RecentAgentConfig(
            configId: configId,
            harness: harness,
            model: model.isEmpty ? nil : model,
            effort: effort.isEmpty ? nil : effort,
            observedAt: Date(),
            source: "launch",
            fieldSources: ["model": "launch", "effort": "launch"]
        )
        DispatchQueue.global(qos: .utility).async {
            try? AgentConfigLibraryStore.shared.recordRecent(recent)
        }
    }

    /// Populate a freshly launched agent surface with the identity the sidebar
    /// would otherwise wait on the agent to report: the pinned model (which
    /// process detection can't infer) and a placeholder title. Written with
    /// source `.declare` so a later explicit `set-agent` / `set-title` from the
    /// agent or operator cleanly wins. The agent *type* is intentionally not
    /// stamped here — `AgentDetector` owns it authoritatively.
    func stampLaunchIdentity(
        surfaceId: UUID,
        resolvedModel: String
    ) {
        let partial: [String: Any] = [
            MetadataKey.title: String(
                localized: "agent.launch.placeholderTitle",
                defaultValue: "Awaiting first task"
            )
        ]
        _ = try? PanelMetadataStore.shared.setMetadata(
            workspaceId: id,
            surfaceId: surfaceId,
            partial: partial,
            mode: .merge,
            source: .declare
        )
        // `resolvedModel` is the overlay-resolved model the launch actually used
        // (C11-179), so the chip shows what c11 launched with — including a
        // saved-config override, not just the harness base pin. It is a launch
        // stamp (tier `heuristic`): what c11 asked for, so a model detected from
        // the session files or declared by the agent outranks it.
        let model = resolvedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isEmpty {
            _ = try? PanelMetadataStore.shared.setMetadata(
                workspaceId: id,
                surfaceId: surfaceId,
                partial: [MetadataKey.model: model],
                mode: .merge,
                source: .heuristic
            )
        }
        syncPanelTitleFromMetadata(panelId: surfaceId)
        syncSurfacePanelActivityStateForPanel(surfaceId)
    }

    /// Identity-at-birth stamp for `agent.launch` (`c11 launch-agent`). Unlike
    /// `stampLaunchIdentity` (A button), the caller *explicitly requested* this
    /// agent kind, so `terminal_type` is stamped as a declaration too — the
    /// same tier `c11 set-agent` writes, so a later explicit declaration still
    /// cleanly wins, and `AgentDetector`'s heuristic tier never fights it.
    /// Models that don't fit the canonical kebab grammar (e.g. `gpt-5.2`,
    /// `provider/model`) land on the non-canonical `model_label` display hint
    /// instead so the chip still shows them.
    func stampAgentLaunchIdentity(
        surfaceId: UUID,
        kind: String,
        model: String,
        task: String?,
        title: String?
    ) {
        var partial: [String: Any] = [
            MetadataKey.terminalType: kind,
            MetadataKey.title: title?.isEmpty == false
                ? title!
                : String(
                    localized: "agent.launch.placeholderTitle",
                    defaultValue: "Awaiting first task"
                )
        ]
        // The launch model is a stamp (tier `heuristic`), written below apart from
        // the declared identity: detection and `set-agent --model` outrank it.
        var launchModel: [String: Any] = [:]
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty {
            if trimmedModel.range(of: "^[a-z][a-z0-9-]*$", options: .regularExpression) != nil,
               trimmedModel.count <= 64 {
                launchModel[MetadataKey.model] = trimmedModel
            } else {
                launchModel[MetadataKey.modelLabel] = String(trimmedModel.prefix(16))
            }
        }
        if let task = task?.trimmingCharacters(in: .whitespacesAndNewlines), !task.isEmpty {
            partial[MetadataKey.task] = String(task.prefix(128))
        }
        _ = try? PanelMetadataStore.shared.setMetadata(
            workspaceId: id,
            surfaceId: surfaceId,
            partial: partial,
            mode: .merge,
            source: .declare
        )
        if !launchModel.isEmpty {
            _ = try? PanelMetadataStore.shared.setMetadata(
                workspaceId: id,
                surfaceId: surfaceId,
                partial: launchModel,
                mode: .merge,
                source: .heuristic
            )
        }
        syncPanelTitleFromMetadata(panelId: surfaceId)
        syncSurfacePanelActivityStateForPanel(surfaceId)
    }

    /// The A button's plain left-click (C11-203 A1). A launch that declines used
    /// to return into the void: no surface, no error, nothing on screen. Now the
    /// decline opens the picker carrying the reason as its notice bar — the
    /// operator sees *why* nothing launched and is already standing in the one
    /// surface that can fix it (pick another row, or Edit Launch Agents).
    /// The New Agent shortcut (`KeyboardShortcutSettings.Action.newAgent`)
    /// takes this same path for the focused pane, passing its resolved window.
    func launchDefaultAgentFromPanelBar(inPane pane: PaneID, window: NSWindow? = nil) {
        let anchorWindow = window ?? NSApp.currentEvent?.window
        // The clicked A button, read while its click is still the current
        // event: the machine picker and a decline's agent picker both drop
        // from it. `nil` for the keyboard shortcut.
        let buttonScreenRect = anchorWindow.flatMap { MachinePicker.clickedControlScreenRect(in: $0) }
        launchAgentAskingMachine(inPane: pane, config: nil, window: anchorWindow,
                                 anchoringTo: buttonScreenRect) { [weak self] outcome in
            guard let self, let decline = outcome.decline,
                  self.bonsplitController.allPaneIds.contains(pane) else { return }
            self.presentAgentPicker(
                inPane: pane,
                window: anchorWindow,
                anchoringTo: buttonScreenRect,
                notice: decline.message
            )
        }
    }

    func splitTabBar(_ controller: BonsplitController, didRightClickNewTabButton kind: String, inPane pane: PaneID, buttonScreenRect: CGRect) {
        // C11-181: a right-click on the A button opens the rich launch picker
        // popover — it replaces both the old 9-harness menu AND its
        // click-sets-default gesture (design §5/§8.8). The delegate fires
        // synchronously inside the right-click's own dispatch, so the current
        // event's window is the button's window.
        guard kind == "agent" else { return }
        presentAgentPicker(inPane: pane, window: NSApp.currentEvent?.window, anchoringTo: buttonScreenRect)
    }

    /// Present the tier-1 agent launch picker popover anchored to the A button
    /// (design §5.1). `anchorScreenRect` is the right-clicked button's frame;
    /// `nil` (⌘⇧A / menu / a declined left-click) anchors at the window's
    /// top-trailing corner. Row click = launch now; pin / ⌥-click = set default
    /// without launching (C11-181). `notice` seeds the inline notice bar, which
    /// is how a declined A-button launch explains itself (C11-203 A1).
    func presentAgentPicker(
        inPane pane: PaneID,
        window requestedWindow: NSWindow? = nil,
        anchoringTo anchorScreenRect: NSRect? = nil,
        notice: String? = nil
    ) {
        guard let window = requestedWindow ?? NSApp.keyWindow ?? NSApp.mainWindow else { return }

        // Re-probe PATH on every open so a harness installed mid-session lights
        // its rows back up without an app relaunch.
        AgentHarnessInstallProbe.invalidate()

        let controller = AgentPickerController(model: makeAgentPickerModel())
        controller.rebuild = { [weak self] in self?.makeAgentPickerModel() }
        controller.onLaunch = { [weak self] config in
            // A deallocated workspace is still a decline, not a launch — say so
            // rather than closing the popover as if something happened.
            guard let self else { return AgentLaunchDecline.surfaceCreationFailed.message }
            // The A button belongs to a pane. Focus it at launch time so the
            // new agent cannot land as a hidden/background tab — but not at
            // popover-open time, so peeking at the picker from an unfocused
            // pane and pressing Esc doesn't steal the pane focus.
            self.bonsplitController.focusPane(pane)
            // C11H-138: with another machine linked and no machine saved on the
            // config, close this picker and ask which machine next; a decline
            // there reopens this picker with its reason.
            if config.machine == nil,
               MachinePickerModel.shouldAsk(enabled: MachinePickerSettings.isEnabled(),
                                            machines: MachinePicker.liveMachines()) {
                DispatchQueue.main.async { [weak self, weak window] in
                    self?.launchAgentAskingMachine(inPane: pane, config: config, window: window,
                                                   anchoringTo: anchorScreenRect) { outcome in
                        guard let self, let decline = outcome.decline,
                              self.bonsplitController.allPaneIds.contains(pane) else { return }
                        self.presentAgentPicker(inPane: pane, window: window, anchoringTo: anchorScreenRect,
                                                notice: decline.message)
                    }
                }
                return nil
            }
            // A decline keeps the popover open and returns its reason; the
            // controller renders it in the notice bar (C11-203 A1).
            return PanelLineage.shared.withOrigin(.operator) {
                self.attemptAgentPanelLaunch(inPane: pane, explicitConfig: config, source: .aButton)
            }.decline?.message
        }
        controller.onPin = { [weak self] config in
            do {
                try AgentConfigLibraryStore.shared.setDefault(configId: config.id)
            } catch {
                // Pinning an unlaunchable recipe is refused at the store; say so
                // rather than letting the ● quietly fail to move (C11-203 A2).
                return Workspace.pinRefusalMessage(for: error, configName: config.name)
            }
            self?.refreshSplitButtonTooltips()
            return nil
        }
        // Tier-2 ("Edit Launch Agents") is C11-182, now on main: it opens the
        // editor focused on the current default (or a new config when the
        // effective default is a transient with no id). `origin: .popover` lets
        // the sheet order Settings out on close.
        controller.onViewAll = { [weak self, weak window] in
            AgentPickerPresenter.shared.armReturnToPicker {
                guard let self, let window else { return }
                self.presentAgentPicker(inPane: pane, window: window, anchoringTo: anchorScreenRect)
            }
            let eff = AgentConfigLibraryStore.shared.effectiveDefault()
            let focus: AgentConfigEditorFocus = eff.id.isEmpty ? .new : .config(eff.id)
            AppDelegate.shared?.openAgentConfigEditor(focus: focus, origin: .popover)
        }
        // All refusals — not-installed, a declined launch, a refused pin — land
        // in the controller's inline notice bar (no beep, no silence).
        if let notice { controller.showNotice(notice) }

        AgentPickerPresenter.shared.present(controller: controller, in: window, anchoringTo: anchorScreenRect)
    }

    /// Operator-facing sentence for a refused pin (C11-203 A2).
    nonisolated static func pinRefusalMessage(for error: Error, configName: String) -> String {
        if let storeError = error as? AgentConfigLibraryStore.StoreError,
           case .configUnlaunchable = storeError {
            return String(
                format: String(
                    localized: "agentPicker.notice.pinUnlaunchable",
                    defaultValue: "'%@' can't launch as written, so it can't be the default — give it a launch command first."
                ),
                configName
            )
        }
        return String(
            format: String(
                localized: "agentPicker.notice.pinFailed",
                defaultValue: "Couldn't set '%@' as the default — please try again."
            ),
            configName
        )
    }

    /// Build the picker view-model from the current library, registry, a cached
    /// PATH install probe, and the (absent-today) cost catalog.
    private func makeAgentPickerModel() -> AgentPickerModel {
        let library = AgentConfigLibraryStore.shared.current
        let effective = AgentConfigLibraryStore.shared.effectiveDefault()
        let env = AgentPickerEnvironment(
            displayName: { kind in
                AgentRegistry.shared.manifest(forKind: kind)?.displayName
                    ?? AgentType(rawValue: kind)?.displayName ?? kind
            },
            provider: { AgentLaunchStats.provider(harness: $0, model: $1) },
            isInstalled: { AgentHarnessInstallProbe.isInstalled($0) },
            costFor: { ModelCostCatalogStore.shared?.cost(forModel: $0) }
        )
        return AgentPickerModel(library: library, effectiveDefault: effective, env: env)
    }

    func splitTabBar(_ controller: BonsplitController, didRequestClosePane pane: PaneID) {
        let bonsplitTabs = controller.tabs(inPane: pane)
        let paneCount = controller.allPaneIds.count
        let isOnlyPane = paneCount <= 1

        CloseLog.request(
            panel: pane.id,
            workspace: id,
            explicit: true,
            lastSurface: isOnlyPane,
            needsConfirm: true,
            route: "areaConfirm"
        )

        let panelTitles = bonsplitTabs.map { Self.paneClosePanelTitle(for: $0) }
        let title = Self.closePaneConfirmationTitle(panelCount: bonsplitTabs.count, isOnlyPane: isOnlyPane)
        // C11H-24: an area holding an hc terminal says its close ends sessions.
        let areaEndsSession = closeEndsHCSession(panelIds: bonsplitTabs.compactMap { tabIdFromBonsplitTabId($0.id) })
        let message = HCCloseCopy.groupMessage(
            Self.closePaneConfirmationMessage(panelCount: bonsplitTabs.count, isOnlyPane: isOnlyPane),
            endsSession: areaEndsSession
        )
        let confirmLabel = areaEndsSession
            ? HCCloseCopy.groupConfirmLabel
            : Self.closePaneConfirmLabel(panelCount: bonsplitTabs.count, isOnlyPane: isOnlyPane)
        let cancelLabel = String(
            localized: "workspace.closePane.alert.cancel",
            defaultValue: "Cancel"
        )

        let runtime = areaCloseInteractionRuntime
        let paneKey = pane.id
        Task { @MainActor [weak self] in
            let confirmed = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let content = ConfirmContent(
                    title: title,
                    message: message,
                    detailLines: panelTitles,
                    confirmLabel: confirmLabel,
                    cancelLabel: cancelLabel,
                    role: .destructive,
                    style: .criticalDestructive,
                    defaultSelection: bonsplitTabs.count == 1 ? .confirm : nil,
                    source: .local,
                    completion: { result in
                        cont.resume(returning: result == .confirmed)
                    }
                )
                runtime.present(
                    panelId: paneKey,
                    interaction: .confirm(content),
                    dedupeToken: "workspace.closePane"
                )
            }
            guard confirmed, let self else { return }

            if isOnlyPane {
                // The pane structure stays (Bonsplit refuses to remove the
                // last pane and the workspace must always have one). Close
                // every tab in it without per-tab confirmation — the user
                // already accepted the bigger "close entire pane" action —
                // then drop a fresh terminal in so the operator isn't left
                // staring at the empty-pane chooser. Matches the user's ask:
                // X always does something, even on the root pane.
                let bonsplitTabsNow = self.bonsplitController.tabs(inPane: pane)
                PanelLineage.shared.withCloseBatch {
                    for bonsplitTab in bonsplitTabsNow {
                        self.forceCloseBonsplitTabIds.insert(bonsplitTab.id)
                        _ = self.bonsplitController.closeTab(bonsplitTab.id)
                    }
                }
                _ = self.newTerminalSurface(inPane: pane)
            } else {
                guard self.bonsplitController.allPaneIds.contains(pane) else { return }
                // Pre-load forceCloseTabIds so Bonsplit's shouldClosePane veto
                // (which fires when any terminal in the pane is busy / not at
                // an idle prompt) doesn't silently swallow the close after the
                // user already confirmed the pane-level action. Mirrors the
                // isOnlyPane branch above.
                for bonsplitTab in self.bonsplitController.tabs(inPane: pane) {
                    self.forceCloseBonsplitTabIds.insert(bonsplitTab.id)
                }
                _ = self.bonsplitController.closePane(pane)
            }
        }
    }

    private static func paneClosePanelTitle(for bonsplitTab: Bonsplit.Tab) -> String {
        let trimmed = bonsplitTab.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return String(
            localized: "workspace.closePane.alert.tab.untitled",
            defaultValue: "Untitled panel"
        )
    }

    private static func closePaneConfirmationTitle(panelCount: Int, isOnlyPane: Bool) -> String {
        // Always "entire pane" — the differentiator vs Close Tab is the
        // word "entire" (rendered with emphasis in the card view), so the
        // wording stays uniform across tab counts.
        _ = panelCount
        if isOnlyPane {
            return String(
                localized: "workspace.closePane.alert.title.only",
                defaultValue: "Reset entire area?"
            )
        }
        return String(
            localized: "workspace.closePane.alert.title",
            defaultValue: "Close this area?"
        )
    }

    private static func closePaneConfirmLabel(panelCount: Int, isOnlyPane: Bool) -> String {
        _ = panelCount
        if isOnlyPane {
            return String(
                localized: "workspace.closePane.alert.confirm.only",
                defaultValue: "Reset Entire Area"
            )
        }
        return String(
            localized: "workspace.closePane.alert.confirm",
            defaultValue: "Close Area"
        )
    }

    private static func closePaneConfirmationMessage(panelCount: Int, isOnlyPane: Bool) -> String {
        if isOnlyPane {
            if panelCount <= 0 {
                return String(
                    localized: "workspace.closePane.alert.body.only.empty",
                    defaultValue: "This area has no panels. A new terminal will replace it."
                )
            }
            if panelCount == 1 {
                return String(
                    localized: "workspace.closePane.alert.body.only.one",
                    defaultValue: "Current panel that will be closed (a new terminal will replace it):"
                )
            }
            return String(
                localized: "workspace.closePane.alert.body.only.many",
                defaultValue: "Current panels that will be closed (a new terminal will replace them):"
            )
        }

        if panelCount <= 0 {
            return String(
                localized: "workspace.closePane.alert.body.empty",
                defaultValue: "This area will be removed from the workspace. This cannot be undone."
            )
        }
        if panelCount == 1 {
            return String(
                localized: "workspace.closePane.alert.body.one",
                defaultValue: "Current panel that will be closed:"
            )
        }
        return String(
            localized: "workspace.closePane.alert.body.many",
            defaultValue: "Current panels that will be closed:"
        )
    }

    /// Handle the "+" toolbar button: create a new tab in the given pane of
    /// the same kind as whatever surface is currently selected in that pane.
    /// Falls back to terminal when the pane has no selection or no matching
    /// panel type.
    private func createNewPanelOfFocusedKind(inPane pane: PaneID) {
        let selectedPanelId = effectiveSelectedPanelId(inPane: pane)
        let panel = selectedPanelId.flatMap { panels[$0] }
        switch panel?.panelType {
        case .browser where PanelTypeAvailability.isEnabled(.browser):
            _ = newBrowserSurface(inPane: pane)
        case .markdown where PanelTypeAvailability.isEnabled(.markdown):
            _ = newMarkdownPanel(inPane: pane)
        case .terminal, .browser, .markdown, .none:
            // Terminal kinds, and any disabled non-terminal kind whose surface
            // is still open, fall back to a terminal so "+" stays useful.
            MachinePicker.ask(.terminal) { [weak self] request in
                _ = self?.newTerminalSurface(inPane: pane, machine: request)
            }
        }
    }

    func splitTabBar(_ controller: BonsplitController, didRequestTabContextAction action: TabContextAction, for bonsplitTab: Bonsplit.Tab, inPane pane: PaneID) {
        let originScope = PanelLineage.shared.enterOrigin(.operator)
        defer { PanelLineage.shared.exitOrigin(originScope) }
        switch action {
        case .rename:
            promptRenamePanel(bonsplitTabId: bonsplitTab.id)
        case .clearName:
            guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id) else { return }
            setPanelCustomTitle(panelId: panelId, title: nil)
        case .closeTab:
            // Route through the same path as clicking the close X so the
            // shouldCloseTab gate (pin protection, dirty-confirm dialog,
            // workspace-on-last-surface routing) runs identically.
            markExplicitClose(bonsplitTabId: bonsplitTab.id)
            _ = controller.closeTab(bonsplitTab.id, inPane: pane)
        case .closePane:
            // Reuse the existing pane-close confirmation flow (same as
            // clicking the trailing-toolbar X on the tab bar). Handles the
            // only-pane-in-workspace degenerate case via "Reset entire pane?"
            // — the pane is reset with a fresh terminal rather than torn down.
            splitTabBar(controller, didRequestClosePane: pane)
        case .closeToLeft:
            closePanelsFromPanelBar(bonsplitTabIdsToLeft(of: bonsplitTab.id, inPane: pane), kind: .toLeft)
        case .closeToRight:
            closePanelsFromPanelBar(bonsplitTabIdsToRight(of: bonsplitTab.id, inPane: pane), kind: .toRight)
        case .closeOthers:
            closePanelsFromPanelBar(bonsplitTabIdsToCloseOthers(of: bonsplitTab.id, inPane: pane), kind: .others)
        case .move:
            promptMovePanel(bonsplitTabId: bonsplitTab.id)
        case .newTerminalToRight:
            createTerminalToRight(of: bonsplitTab.id, inPane: pane)
        case .newBrowserToRight:
            createBrowserToRight(of: bonsplitTab.id, inPane: pane)
        case .reload:
            guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id),
                  let browser = browserPanel(for: panelId) else { return }
            browser.reload()
        case .duplicate:
            duplicateBrowserToRight(anchorBonsplitTabId: bonsplitTab.id, inPane: pane)
        case .togglePin:
            guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id) else { return }
            let shouldPin = !pinnedPanelIds.contains(panelId)
            setPanelPinned(panelId: panelId, pinned: shouldPin)
        case .markAsRead:
            guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id) else { return }
            clearManualUnread(panelId: panelId)
        case .markAsUnread:
            guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id) else { return }
            markPanelUnread(panelId)
        case .toggleZoom:
            guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id) else { return }
            toggleSplitZoom(panelId: panelId)
        case .clearColor:
            guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id) else { return }
            setPanelCustomColor(panelId: panelId, color: nil)
        case .chooseCustomColor:
            guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id) else { return }
            promptCustomPanelColor(panelId: panelId)
        case .surfaceDetails:
            showSurfaceDetails(forBonsplitTabId: bonsplitTab.id)
        case .copySurfaceRef:
            copySurfaceRef(forBonsplitTabId: bonsplitTab.id)
        case .copyLink:
            copyPanelLink(forBonsplitTabId: bonsplitTab.id)
        @unknown default:
            break
        }
    }

    /// Copy the tab's `surface:N` handle to the clipboard and show a brief
    /// confirmation HUD. Routed from the tab right-click menu's copy item.
    func copySurfaceRef(forBonsplitTabId bonsplitTabId: TabID) {
        guard let panel = panel(for: bonsplitTabId) else { return }
        let ref = TerminalController.shared.surfaceRefOnly(forSurfaceUUID: panel.id)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(ref, forType: .string)
        let copied = String(localized: "copyHUD.copiedPrefix", defaultValue: "Copied")
        CopyConfirmationHUD.show(message: "\(copied) \(ref)")
    }

    /// Copy the clicked panel's durable navigation URL, without changing focus.
    func copyPanelLink(forBonsplitTabId bonsplitTabId: TabID) {
        guard let panel = panel(for: bonsplitTabId) else { return }
        let link = PanelLinkFormat.url(kind: .panel, id: panel.id)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(link, forType: .string)
        pasteboard.setString(link, forType: .URL)
        CopyConfirmationHUD.show(message: String(localized: "copyHUD.linkCopied", defaultValue: "Link Copied"))
    }

    /// Open the Surface Details panel for the surface backing a tab. Routed
    /// from the tab right-click menu; the panel shows the `surface:N` /
    /// `tab:N` handles plus the surface metadata manifest.
    func showSurfaceDetails(forBonsplitTabId bonsplitTabId: TabID) {
        guard let panel = panel(for: bonsplitTabId) else { return }
        showSurfaceDetails(for: panel)
    }

    /// Open the Surface Details panel for a specific panel. Routed from the
    /// command palette (which targets the focused panel directly).
    func showSurfaceDetails(for panel: any Panel) {
        let kind: PanelManifestKind
        switch panel.panelType {
        case .terminal:
            kind = .terminal
        case .browser:
            kind = .browser
        case .markdown:
            kind = .markdown
        }
        PanelManifestViewerWindowController.show(
            workspaceId: id,
            surfaceId: panel.id,
            kind: kind
        )
    }

    func splitTabBar(_ controller: BonsplitController, didSelectTabColorPaletteEntry hex: String, for bonsplitTab: Bonsplit.Tab, inPane pane: PaneID) {
        guard let panelId = tabIdFromBonsplitTabId(bonsplitTab.id) else { return }
        setPanelCustomColor(panelId: panelId, color: hex)
    }

    private func promptCustomPanelColor(panelId: UUID) {
        let seed = panelCustomColors[panelId] ?? "#1565C0"
        let alert = NSAlert()
        alert.messageText = String(
            localized: "alert.tabColor.title",
            defaultValue: "Custom Panel Color"
        )
        alert.informativeText = String(
            localized: "alert.tabColor.message",
            defaultValue: "Enter a hex color in the format #RRGGBB."
        )

        let input = NSTextField(string: seed)
        input.placeholderString = "#1565C0"
        input.frame = NSRect(x: 0, y: 0, width: 240, height: 22)
        alert.accessoryView = input
        alert.addButton(withTitle: String(
            localized: "alert.tabColor.apply",
            defaultValue: "Apply"
        ))
        alert.addButton(withTitle: String(
            localized: "alert.tabColor.cancel",
            defaultValue: "Cancel"
        ))

        let alertWindow = alert.window
        alertWindow.initialFirstResponder = input
        DispatchQueue.main.async {
            alertWindow.makeFirstResponder(input)
            input.selectText(nil)
        }

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        let raw = input.stringValue
        guard let normalized = WorkspaceColorSettings.addCustomColor(raw) else {
            // Reuse the existing invalid-color path; mirror messaging used by
            // the workspace color flow so users see a consistent explanation.
            let invalid = NSAlert()
            invalid.alertStyle = .warning
            invalid.messageText = String(
                localized: "alert.invalidColor.title",
                defaultValue: "Invalid Color"
            )
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            invalid.informativeText = trimmed.isEmpty
                ? String(localized: "alert.invalidColor.emptyMessage", defaultValue: "Enter a hex color in the format #RRGGBB.")
                : String(localized: "alert.invalidColor.invalidMessage", defaultValue: "\"\(trimmed)\" is not a valid hex color. Use #RRGGBB.")
            invalid.addButton(withTitle: String(localized: "alert.invalidColor.ok", defaultValue: "OK"))
            _ = invalid.runModal()
            return
        }
        setPanelCustomColor(panelId: panelId, color: normalized)
        // Refresh the bonsplit palette so newly-added custom colors are
        // immediately visible in subsequent submenu opens.
        bonsplitController.tabColorPalette = Self.bonsplitTabColorPalette()
    }

    func splitTabBar(_ controller: BonsplitController, didChangeGeometry snapshot: LayoutSnapshot) {
        // Journal any area that vanished before its frame is replaced.
        reconcileClosedAreasAndRepaintDividers(controller)
        rememberAreaFramesForJournal(snapshot)
        // C11-527: a divider moved or an area resized; drop any divider the
        // overlays painted at the old geometry. Drags arrive debounced (50 ms).
        PortalOverlayRepaint.requestAllWindows(reason: "area.geometry")
        scheduleTerminalGeometryReconcile()
        if !isDetachingCloseTransaction {
            scheduleFocusReconcile()
        }
    }

    // No post-close polling refresh loop: we rely on view invariants and Ghostty's wakeups.

    // MARK: C11-527 area journal and divider repaint

    private static func journalFrame(_ rect: PixelRect) -> [String: Double] {
        ["x": rect.x, "y": rect.y, "width": rect.width, "height": rect.height]
    }

    private func rememberAreaFramesForJournal(_ snapshot: LayoutSnapshot) {
        var frames: [UUID: [String: Double]] = [:]
        for pane in snapshot.panes {
            guard let id = UUID(uuidString: pane.paneId) else { continue }
            frames[id] = Self.journalFrame(pane.frame)
        }
        lastAreaFramesForJournal = frames
    }

    private func journalAreaSplitAndRepaintDividers(
        _ controller: BonsplitController,
        originalPane: PaneID,
        newPane: PaneID,
        orientation: SplitOrientation
    ) {
        // The tree already holds the new split, so its fractions are exact even
        // before SwiftUI lays the views out.
        reconcileClosedAreasAndRepaintDividers(controller)
        let snapshot = controller.layoutSnapshot()
        rememberAreaFramesForJournal(snapshot)
        let hasContainer = snapshot.containerFrame.width > 0 && snapshot.containerFrame.height > 0
        EventEmitter.shared.emitAreaSplit(
            workspace: id,
            area: newPane.id,
            originalArea: originalPane.id,
            orientation: orientation.rawValue,
            containerFrame: hasContainer ? Self.journalFrame(snapshot.containerFrame) : nil,
            frame: hasContainer ? lastAreaFramesForJournal[newPane.id] : nil,
            originalFrame: hasContainer ? lastAreaFramesForJournal[originalPane.id] : nil
        )
        PortalOverlayRepaint.requestAllWindows(reason: "area.split")
    }

    /// Emits `area.closed` once for every area that left the tree since the last
    /// look, and repaints the divider overlays when any did.
    private func reconcileClosedAreasAndRepaintDividers(_ controller: BonsplitController) {
        let current = Set(controller.allPaneIds.map(\.id))
        let closed = knownAreaIdsForJournal.subtracting(current)
        knownAreaIdsForJournal = current
        guard !closed.isEmpty else { return }
        for area in closed.sorted(by: { $0.uuidString < $1.uuidString }) {
            let lastFrame = lastAreaFramesForJournal.removeValue(forKey: area)
            EventEmitter.shared.emitAreaClosed(workspace: id, area: area, lastFrame: lastFrame)
        }
        PortalOverlayRepaint.requestAllWindows(reason: "area.closed")
    }
}

/// C11-563: what the sidebar's Rename Workspace field shows. The field holds
/// the custom name (empty when there is none) and its placeholder is the
/// automatic name, so an empty field reads as what saving it does: the
/// workspace goes back to its automatic name (`Workspace.setCustomTitle`
/// treats empty input as a clear).
struct WorkspaceRenameForm: Equatable {
    let initialText: String
    let placeholder: String

    @MainActor
    init(workspace: Workspace) {
        initialText = workspace.hasCustomTitle
            ? (workspace.customTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
            : ""
        placeholder = workspace.automaticTitle
    }

    static var message: String {
        String(
            localized: "alert.renameWorkspace.emptyResets",
            defaultValue: "Leave the name empty to use the automatic name."
        )
    }
}

// MARK: - Theme schema 2: state colours and the panel strip

/// A schema-2 theme's `[states]` as hex. Each field is nil when the theme
/// leaves it unset, and the view keeps c11's colour. Colours only: which
/// state a panel is in, and the attention rules, stay c11's.
struct ThemeStatePalette: Equatable, Sendable {
    var waiting: String?
    var waitingInk: String?
    var running: String?
    var idle: String?
    var cold: String?
    var flag: String?
    var unread: String?
    var notification: String?
    var usageLimit: String?

    static let unset = ThemeStatePalette()

    /// States from one resolved snapshot (the sidebar resolves its style from one).
    static func from(snapshot: ResolvedThemeSnapshot, context: ThemeContext) -> ThemeStatePalette {
        func hex(_ role: ThemeStyleRole) -> String? {
            guard let color = snapshot.resolveStyleColor(role, context: context) else { return nil }
            return color.hexString(includeAlpha: color.alphaComponent < 0.999)
        }
        return ThemeStatePalette(
            waiting: hex(.stateWaiting),
            waitingInk: hex(.stateWaitingInk),
            running: hex(.stateRunning),
            idle: hex(.stateIdle),
            cold: hex(.stateCold),
            flag: hex(.stateFlag),
            unread: hex(.stateUnread),
            notification: hex(.stateNotification),
            usageLimit: hex(.stateUsageLimit)
        )
    }

    /// The active theme's states. Schema-1 themes define none, so they read `.unset`.
    @MainActor
    static func current(context: ThemeContext, manager: ThemeManager = .shared) -> ThemeStatePalette {
        guard manager.isEnabled else { return .unset }
        func hex(_ role: ThemeStyleRole) -> String? {
            guard let color: NSColor = manager.style(role, context: context) else { return nil }
            return color.hexString(includeAlpha: color.alphaComponent < 0.999)
        }
        return ThemeStatePalette(
            waiting: hex(.stateWaiting),
            waitingInk: hex(.stateWaitingInk),
            running: hex(.stateRunning),
            idle: hex(.stateIdle),
            cold: hex(.stateCold),
            flag: hex(.stateFlag),
            unread: hex(.stateUnread),
            notification: hex(.stateNotification),
            usageLimit: hex(.stateUsageLimit)
        )
    }
}

/// The panel strip's schema-2 values (C11H-144, -145, -148), resolved once per
/// chrome apply and handed to bonsplit. `.unset` leaves the strip as today.
struct ThemeStripStyle: Equatable {
    var textColors = BonsplitConfiguration.Appearance.TabTextColors()
    var textStyle = BonsplitConfiguration.Appearance.TabTextStyle.unset
    var selection: BonsplitTabSelectionStyle = .indicator
    /// The selected tab's fill (`chrome.tabBar.activeFill`), only when the theme sets it.
    var activeFillHex: String?
    var hoverBrackets = false
    /// `ornaments.scanlines`: overlay opacity over the strip, nil when off.
    var scanlinesOpacity: Double?

    static let unset = ThemeStripStyle()

    init() {}

    /// What an appearance carries now, for the no-op guard.
    init(appearance: BonsplitConfiguration.Appearance) {
        textColors = appearance.tabTextColors
        textStyle = appearance.tabTextStyle
        selection = appearance.tabSelectionStyle
        activeFillHex = appearance.chromeColors.activeFillHex
        hoverBrackets = appearance.tabHoverBrackets
        scanlinesOpacity = appearance.chromeScanlinesOpacity
    }

    func apply(to appearance: inout BonsplitConfiguration.Appearance) {
        appearance.tabTextColors = textColors
        appearance.tabTextStyle = textStyle
        appearance.tabSelectionStyle = selection
        appearance.chromeColors.activeFillHex = activeFillHex
        appearance.tabHoverBrackets = hoverBrackets
        appearance.chromeScanlinesOpacity = scanlinesOpacity
    }

    /// The active theme's strip. `themedPathLive` is the bonsplit themed path
    /// (its debug flag, or a schema-2 theme); off, the strip stays as today.
    @MainActor
    static func current(context: ThemeContext, themedPathLive: Bool, manager: ThemeManager = .shared) -> ThemeStripStyle {
        guard manager.isEnabled, themedPathLive else { return .unset }
        func hex(_ color: NSColor?) -> String? {
            color.map { $0.hexString(includeAlpha: $0.alphaComponent < 0.999) }
        }
        var style = ThemeStripStyle()
        style.textColors = .init(
            textHex: hex(manager.style(.tabText, context: context)),
            textSecondaryHex: hex(manager.style(.tabTextSecondary, context: context)),
            activeTextHex: hex(manager.style(.tabActiveText, context: context)),
            numberHex: hex(manager.style(.tabNumber, context: context))
        )
        style.textStyle = tabTextStyle(from: manager.textStyle(.tab, context: context))
        style.selection = selection(from: manager.style(.tabSelection, context: context))
        // activeFill is a schema-1 role every schema-1 theme writes but bonsplit
        // never drew, so only a schema-2 theme's value replaces bonsplit's own
        // selected fill (stage11 with the debug flag keeps today's).
        // c11 (C11H-197): the context's theme, which is the window's override when it has one.
        if manager.themeOwnsChrome(context: context), manager.theme(for: context).stringValue(for: .tabBar_activeFill) != nil {
            style.activeFillHex = hex(manager.resolve(.tabBar_activeFill, context: context))
        }
        style.hoverBrackets = (manager.style(.ornamentHoverBrackets, context: context) as Bool?) ?? false
        style.scanlinesOpacity = ThemeOrnaments.scanlinesOpacity(manager.style(.ornamentScanlines, context: context))
        return style
    }

    /// `geometry.tabSelection`; unset or unknown keeps today's indicator.
    static func selection(from raw: String?) -> BonsplitTabSelectionStyle {
        raw.flatMap(BonsplitTabSelectionStyle.init(rawValue:)) ?? .indicator
    }

    /// `[type.tab]` for bonsplit. A family that is not installed falls back to
    /// SF Mono when its name says mono, else the system font.
    static func tabTextStyle(
        from style: ThemeTextStyle,
        isAvailable: (String) -> Bool = ThemeFontFamily.isAvailable
    ) -> BonsplitConfiguration.Appearance.TabTextStyle {
        guard !style.isUnset else { return .unset }
        var family = style.familyName
        if let name = family, !isAvailable(name) {
            family = name.localizedCaseInsensitiveContains("mono") ? "system-mono" : nil
        }
        return .init(
            familyName: family,
            scale: style.scale.map { CGFloat($0) },
            weight: style.weight.flatMap(BonsplitFontWeight.init(rawValue:)),
            uppercase: style.uppercase ?? false,
            trackingEm: style.tracking.map { CGFloat($0) }
        )
    }
}

/// C11H-306: one headless composer read and the hc record it was taken against. A new status, turn or status
/// time means the agent moved since, so the read no longer steers a decision. Its age is monotonic: a clock
/// change never makes an old read look fresh.
struct MailboxHeadlessComposerRead {
    static let freshnessNanoseconds: UInt64 = 1_500_000_000

    let observation: HCComposerObservation
    let atUptime: UInt64
    let status: String?
    let turn: Int64?
    let statusMilliseconds: Int64?

    var isFresh: Bool { HCMonotonic.now &- atUptime <= Self.freshnessNanoseconds }

    init(observation: HCComposerObservation, atUptime: UInt64 = HCMonotonic.now, record: HCTerminalRecord?) {
        self.observation = observation
        self.atUptime = atUptime
        status = record?.status
        turn = record?.turn
        statusMilliseconds = record?.statusTimestampMilliseconds
    }

    func matches(_ record: HCTerminalRecord?) -> Bool {
        status == record?.status && turn == record?.turn && statusMilliseconds == record?.statusTimestampMilliseconds
    }
}

/// C11H-306: what starting a headless ring charged the ledger, so an attempt that put no byte out can give it back.
struct MailboxHeadlessAttemptCharge {
    let at: Date
    let priorRungEpoch: String?
    let priorRungAt: Date?
}

/// C11H-306: one composer read handed out of an input check, to name the hold it explains.
final class HCComposerObservationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var observation: HCComposerObservation?
    func set(_ value: HCComposerObservation) { lock.lock(); observation = value; lock.unlock() }
    var value: HCComposerObservation? { lock.lock(); defer { lock.unlock() }; return observation }
}
