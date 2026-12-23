import Foundation
import Bonsplit

/// Dependencies that `WorkspaceLayoutExecutor.apply` does not own — passed in
/// so the executor stays decoupled from the socket layer (for tests) and the
/// v2 ref layer (for the future socket handler in commit 8b).
///
/// `workspaceRefMinter`/`surfaceRefMinter`/`paneRefMinter` map a live UUID to
/// its v2 ref string (`workspace:N` / `surface:N` / `pane:N`). The socket
/// handler wires these to `TerminalController.v2Ref`; tests can supply a
/// synthetic minter that derives a stable string from the UUID.
@MainActor
struct WorkspaceLayoutExecutorDependencies {
    var workspaceManager: WorkspaceManager
    var workspaceRefMinter: (UUID) -> String
    var surfaceRefMinter: (UUID) -> String
    var paneRefMinter: (UUID) -> String
    /// ACB-06 supplies the live Workspace/BrowserPanel mutation. Keeping it
    /// injected lets this persistence lane compile without hotspot edits.
    var applyCompanionLink: (@MainActor (Workspace, UUID, UUID) throws -> Void)?

    init(
        workspaceManager: WorkspaceManager,
        workspaceRefMinter: @escaping (UUID) -> String,
        surfaceRefMinter: @escaping (UUID) -> String,
        paneRefMinter: @escaping (UUID) -> String,
        applyCompanionLink: (@MainActor (Workspace, UUID, UUID) throws -> Void)? = nil
    ) {
        self.workspaceManager = workspaceManager
        self.workspaceRefMinter = workspaceRefMinter
        self.surfaceRefMinter = surfaceRefMinter
        self.paneRefMinter = paneRefMinter
        self.applyCompanionLink = applyCompanionLink
    }
}

/// App-side executor for `WorkspaceApplyPlan`. One `apply` call materializes
/// an entire workspace (workspace create, layout tree, titles, descriptions,
/// surface/pane metadata, terminal initial commands) in one transaction.
///
/// The executor runs on the main actor (AppKit/bonsplit state). Two entry
/// points:
///
/// - `apply(_:options:dependencies:)` creates a new workspace and applies
///   the plan to it. Used by Phase 0 `c11 workspace apply` and Phase 1
///   `c11 restore` (default behaviour).
/// - `applyToExistingWorkspace(_:options:dependencies:existingWorkspaceId:)`
///   replaces an existing workspace's content by closing it and applying
///   the plan in its place. Used by Phase 1 `c11 restore --in-place`. See
///   the method's own doc comment for the UUID-change caveat.
///
/// Partial-failure semantics: validation failures short-circuit before any
/// UI state mutates (`ApplyResult.workspaceRef` stays empty). Anything after
/// workspace creation appends `ApplyFailure` records but leaves the workspace
/// on-screen, matching the truncate-on-failure behaviour of other workspace
/// creation paths rather than silent disappearance.
@MainActor
enum WorkspaceLayoutExecutor {

    /// Execute `plan`. Returns an `ApplyResult` with timings and any
    /// partial-failure warnings. Never throws.
    ///
    /// Synchronous in Phase 0 — the walk has no await points. Phase 1's
    /// readiness pass (awaiting `ready` on each surface) will upgrade this
    /// to `async`, at which point callers gain real backpressure.
    static func apply(
        _ plan: WorkspaceApplyPlan,
        options: ApplyOptions = ApplyOptions(),
        dependencies: WorkspaceLayoutExecutorDependencies
    ) -> ApplyResult {
        let total = StepClock()
        var timings: [StepTiming] = []
        var warnings: [String] = []
        var failures: [ApplyFailure] = []
        var companionDiagnostics: [CompanionPlanDiagnostic] = []

        // Step 1 — validate the plan locally before any AppKit state changes.
        let validateClock = StepClock()
        if let failure = validate(plan: plan) {
            timings.append(StepTiming(step: "validate", durationMs: validateClock.elapsedMs))
            failures.append(failure)
            warnings.append(failure.message)
            timings.append(StepTiming(step: "total", durationMs: total.elapsedMs))
            return ApplyResult(
                workspaceRef: "",
                surfaceRefs: [:],
                paneRefs: [:],
                timings: timings,
                warnings: warnings,
                failures: failures
            )
        }
        timings.append(StepTiming(step: "validate", durationMs: validateClock.elapsedMs))

        // C11H-396: a terminal leaf on a machine whose routed link c11 won't
        // use is refused up front, as `--on` is. It leaves the layout before
        // the walk, so it never starts an area or seeds a split and every
        // other leaf is made: an area it leaves empty goes, and that area's
        // split collapses to its other side. A plan with nothing left fails
        // before any workspace exists.
        let refusedLeaves = refusedRemoteLeaves(plan, unusable: MachinePicker.liveUnusable())
        for refused in refusedLeaves {
            failures.append(refused.failure)
            warnings.append(refused.failure.message)
        }
        let refusedIds = Set(refusedLeaves.map(\.surfaceId))
        guard let layout = refusedIds.isEmpty
            ? Optional(plan.layout)
            : pruned(plan.layout, removing: refusedIds) else {
            timings.append(StepTiming(step: "total", durationMs: total.elapsedMs))
            return ApplyResult(
                workspaceRef: "",
                surfaceRefs: [:],
                paneRefs: [:],
                timings: timings,
                warnings: warnings,
                failures: failures
            )
        }

        // Step 2 — create the workspace. The executor always opts out of
        // welcome/default-grid auto-spawns so the layout walker owns the
        // tree shape entirely; the `autoWelcomeIfNeeded` field on options
        // is informational for future callers.
        let createClock = StepClock()
        let workspace = dependencies.workspaceManager.addWorkspace(
            workingDirectory: plan.workspace.workingDirectory,
            initialTerminalCommand: nil,
            select: options.select,
            eagerLoadTerminal: false,
            autoWelcomeIfNeeded: false
        )
        if let title = plan.workspace.title {
            workspace.setCustomTitle(title)
        }
        if let color = plan.workspace.customColor {
            let resolvedHex = Self.resolveColorToHex(color)
            if let hex = resolvedHex {
                workspace.setCustomColor(hex)
            } else {
                let localizedFormat = String(
                    localized: "workspace.apply.unknownColorName",
                    defaultValue: "Unknown color name or invalid hex: %@"
                )
                let failure = ApplyFailure(
                    code: "unknown_color_name",
                    step: "workspace.create",
                    message: String(format: localizedFormat, color)
                )
                failures.append(failure)
                warnings.append(failure.message)
            }
        }
        timings.append(StepTiming(step: "workspace.create", durationMs: createClock.elapsedMs))

        // Step 3 — apply workspace-level metadata (operator-authored).
        if let entries = plan.workspace.metadata, !entries.isEmpty {
            let metaClock = StepClock()
            warnings.append(contentsOf: applyWorkspaceMetadata(entries) { key, value in
                try workspace.setMetadataValues([key: value])
            })
            timings.append(StepTiming(
                step: "metadata.workspace.write",
                durationMs: metaClock.elapsedMs
            ))
        }

        // Index the plan's surfaces by id so the walker can look up each leaf
        // without a linear search. Validation already rejected duplicates.
        let surfacesById = Dictionary(
            uniqueKeysWithValues: plan.surfaces.map { ($0.id, $0) }
        )

        // Steps 4-5 — walk the layout tree and materialize splits/surfaces.
        //
        // The walker maintains a `planSurfaceIdToPanelId` map so later
        // commits can translate plan-local ids to live UUIDs for metadata
        // writes (commit 5) and ref assembly (commit 6).
        var walkState = WalkState(
            workspace: workspace,
            surfacesById: surfacesById,
            warnings: warnings,
            failures: failures,
            timings: timings,
            selectAllowed: options.select
        )

        // Resolve the seed panel that `addWorkspace` produced in the root
        // pane. Every path below expects at least one seed; if it isn't
        // available yet, record a partial failure and return what we have.
        guard let seedPanel = workspace.focusedTerminalPanel,
              let rootPaneId = workspace.paneIdForPanel(seedPanel.id) else {
            let failure = ApplyFailure(
                code: "seed_panel_missing",
                step: "layout.walk",
                message: "TabManager.addWorkspace did not provide a resolvable seed terminal panel"
            )
            failures.append(failure)
            warnings.append(failure.message)
            let workspaceRef = dependencies.workspaceRefMinter(workspace.id)
            timings.append(StepTiming(step: "total", durationMs: total.elapsedMs))
            return ApplyResult(
                workspaceRef: workspaceRef,
                surfaceRefs: [:],
                paneRefs: [:],
                timings: timings,
                warnings: warnings,
                failures: failures
            )
        }

        walkState.materialize(
            layout,
            intoPane: rootPaneId,
            anchor: .seedTerminal(seedPanel)
        )

        // Apply divider positions by walking the plan tree alongside the
        // live bonsplit tree. Same shape as
        // `Workspace.applySessionDividerPositions`; a no-op for trees with
        // only default 0.5 dividers. A plan/live shape mismatch (e.g., a
        // pane on the live side where the plan expected a split — which
        // would indicate a walker fault or an unsupported plan) now emits
        // a typed ApplyFailure instead of being dropped silently (I4c).
        let dividerFailures = applyDividerPositions(
            planNode: layout,
            liveNode: workspace.bonsplitController.treeSnapshot(),
            workspace: workspace
        )
        for failure in dividerFailures {
            walkState.failures.append(failure)
            walkState.warnings.append(failure.message)
        }

        // Step 6 — resolve browser companion links only after every surface
        // has been materialized. This is what makes forward references and a
        // browser-before-agent plan deterministic.
        func recordCompanionDiagnostic(
            _ code: CompanionPlanDiagnosticCode,
            source: String,
            target: String?,
            detail: String? = nil
        ) {
            let message = CompanionPlanDiagnosticMessage.localized(
                code: code,
                sourcePlanID: source,
                targetPlanID: target,
                detail: detail
            )
            companionDiagnostics.append(CompanionPlanDiagnostic(
                code: code,
                severity: .error,
                sourcePlanID: source,
                targetPlanID: target
            ))
            walkState.warnings.append(message)
            walkState.failures.append(ApplyFailure(
                code: code.rawValue,
                step: "surface[\(source)].companion_link.apply",
                message: message
            ))
        }

        for sourceSpec in plan.surfaces {
            guard let targetPlanID = sourceSpec.linkedAgentSurfacePlanId else { continue }
            guard sourceSpec.kind == .browser else {
                recordCompanionDiagnostic(
                    .sourceNotBrowser,
                    source: sourceSpec.id,
                    target: targetPlanID
                )
                continue
            }
            guard let targetSpec = surfacesById[targetPlanID] else {
                recordCompanionDiagnostic(
                    .targetMissing,
                    source: sourceSpec.id,
                    target: targetPlanID
                )
                continue
            }
            guard targetSpec.kind == .terminal else {
                recordCompanionDiagnostic(
                    .targetNotTerminal,
                    source: sourceSpec.id,
                    target: targetPlanID
                )
                continue
            }
            guard AgentIdentityPolicy.isAgentKind(targetSpec.declaredAgentKind) else {
                recordCompanionDiagnostic(
                    .targetNotAgent,
                    source: sourceSpec.id,
                    target: targetPlanID
                )
                continue
            }
            guard let sourcePanelID = walkState.planSurfaceIdToPanelId[sourceSpec.id],
                  let targetPanelID = walkState.planSurfaceIdToPanelId[targetPlanID],
                  let applyCompanionLink = dependencies.applyCompanionLink else {
                recordCompanionDiagnostic(
                    .applyFailed,
                    source: sourceSpec.id,
                    target: targetPlanID
                )
                continue
            }
            do {
                try applyCompanionLink(workspace, sourcePanelID, targetPanelID)
            } catch {
                recordCompanionDiagnostic(
                    .applyFailed,
                    source: sourceSpec.id,
                    target: targetPlanID,
                    detail: String(describing: error)
                )
            }
        }

        // Step 7 — terminal initial commands. TerminalPanel.sendText
        // auto-queues pre-ready and flushes when the Ghostty surface comes
        // up, so the executor does not need to await readiness here.
        //
        // Phase 0 parity rule: whether a command is "present" is decided
        // from the **raw** `SurfaceSpec.command`, not a trimmed copy.
        // Phase 0 sent the raw string to the terminal as long as it was
        // non-nil — a command of `" "` (whitespace-only) was delivered
        // verbatim. Trimming before the presence check would silently
        // route whitespace-only commands into the registry, which
        // returns `nil`, and the terminal would never receive the
        // space. This matters for fixtures and blueprints that use a
        // space to "kick" the shell into printing a prompt.
        //
        // Phase 1: when `options.restartRegistry` is non-nil **and**
        // `SurfaceSpec.command` is genuinely `nil`, consult the registry
        // with `(terminal_type, claude.session_id, surface.metadata)`
        // and use the returned command. A registry miss (types matched
        // but session id absent, etc.) emits a `restart_registry_declined`
        // ApplyFailure for observability without aborting the walk.
        for surfaceSpec in plan.surfaces {
            guard surfaceSpec.kind == .terminal,
                  let panelId = walkState.planSurfaceIdToPanelId[surfaceSpec.id],
                  let terminalPanel = workspace.panels[panelId] as? TerminalPanel else {
                continue
            }
            let effectiveCommand: String?
            let usedRegistry: Bool
            if let rawCommand = surfaceSpec.command {
                // Explicit command — Phase 0 rule: deliver verbatim,
                // including whitespace-only strings. Registry is not
                // consulted when the plan declared a command at all.
                effectiveCommand = rawCommand
                usedRegistry = false
            } else if surfaceSpec.machine != nil, options.restartRegistry != nil {
                // C11H-365 (L4): a linked machine's terminal is restored on that
                // machine and never gets a synthesized restart: its agent
                // metadata came from that machine.
                walkState.warnings.append("restart not synthesized for surface[\(surfaceSpec.id)]: a linked machine's terminal")
                effectiveCommand = nil
                usedRegistry = false
            } else if let registry = options.restartRegistry {
                let surfaceMeta = stringMetadata(surfaceSpec.metadata)
                let terminalType = surfaceMeta[PanelMetadataKeyName.terminalType]
                let sessionId = surfaceMeta[PanelMetadataKeyName.claudeSessionId]
                let synthesized = registry.resolveCommand(
                    terminalType: terminalType,
                    sessionId: sessionId,
                    metadata: surfaceMeta
                )
                if synthesized == nil, (terminalType != nil || sessionId != nil) {
                    // Registry saw inputs but declined — make it visible.
                    let message = "restart registry declined for terminal_type=\(terminalType ?? "nil") sessionId=\(sessionId?.prefix(8).description ?? "nil")"
                    walkState.warnings.append(message)
                    walkState.failures.append(ApplyFailure(
                        code: "restart_registry_declined",
                        step: "surface[\(surfaceSpec.id)].command.resolve",
                        message: message
                    ))
                }
                effectiveCommand = synthesized
                usedRegistry = synthesized != nil
            } else {
                effectiveCommand = nil
                usedRegistry = false
            }
            // Genuinely empty commands (`""`) are a no-op under Phase 0
            // too — sendText of zero bytes would write nothing. Skip
            // them to avoid a noisy timing entry. Whitespace-only
            // commands are NOT empty; they reach sendText unchanged.
            guard let cmd = effectiveCommand, !cmd.isEmpty else { continue }
            let cmdClock = StepClock()
            if usedRegistry {
                // Registry-synthesised commands are restart payloads — the
                // surface metadata declared an agent (`terminal_type`) and a
                // captured session, and the operator expects the resume to
                // execute, not sit at the prompt. `sendSubmitFormText` types
                // the bytes (queueing if the surface isn't yet attached) and
                // dispatches a synthetic Return outside the bracketed-paste
                // sequence so the receiving shell or TUI actually submits.
                terminalPanel.surface.sendSubmitFormText(cmd)
            } else if surfaceSpec.submitCommand {
                // Opt-in execute: the blueprint asked for this command to run,
                // not sit at the prompt. `sendSubmitFormText` types the bytes
                // (queueing if the surface isn't yet attached) and dispatches a
                // synthetic Return outside the bracketed-paste sequence so the
                // shell/TUI actually submits.
                terminalPanel.surface.sendSubmitFormText(cmd)
            } else {
                // Explicit `SurfaceSpec.command` — Phase 0 parity. Deliver
                // raw bytes verbatim, including whitespace-only "kick"
                // commands that blueprints use to coax the shell into
                // printing a fresh prompt.
                terminalPanel.sendText(cmd)
            }
            walkState.timings.append(StepTiming(
                step: "surface[\(surfaceSpec.id)].command.enqueue",
                durationMs: cmdClock.elapsedMs
            ))
        }

        // C11-25 commit 8 — rehydrate per-panel + workspace-level
        // lifecycle from the canonical `lifecycle_state` metadata that
        // has been applied above. For hibernated browsers this fires
        // the snapshot+terminate path so the restored workspace
        // matches the pre-snapshot operator intent. Cheap-tier
        // throttled state is implicit from workspace-selection and
        // does not need rehydration here.
        workspace.restoreLifecycleStateFromMetadata()

        // Step 8 — assemble refs. The executor mints refs for every surface
        // and pane that was successfully created; plan-local surface ids map
        // 1:1 to live `surface:N` / `pane:N` refs via the injected minters.
        let refsClock = StepClock()
        var surfaceRefs: [String: String] = [:]
        var paneRefs: [String: String] = [:]
        for (planSurfaceId, panelId) in walkState.planSurfaceIdToPanelId {
            surfaceRefs[planSurfaceId] = dependencies.surfaceRefMinter(panelId)
            if let paneId = workspace.paneIdForPanel(panelId) {
                paneRefs[planSurfaceId] = dependencies.paneRefMinter(paneId.id)
            }
        }
        let workspaceRef = dependencies.workspaceRefMinter(workspace.id)
        walkState.timings.append(StepTiming(
            step: "refs.assemble",
            durationMs: refsClock.elapsedMs
        ))

        timings = walkState.timings
        warnings = walkState.warnings
        failures = walkState.failures

        // Enforce the per-step timeout as a soft limit (I4a). Any step that
        // exceeded options.perStepTimeoutMs emits a typed warning; the
        // executor never aborts — partial-failure semantics per the plan's
        // "truncate-on-failure" principle. A value of 0 disables the
        // check. The synthetic "total" step is exempt; its speed will be measured by
        // the layout-apply perf-lane benchmark (ticket to follow).
        if options.perStepTimeoutMs > 0 {
            let threshold = Double(options.perStepTimeoutMs)
            for timing in timings where timing.step != "total" && timing.durationMs > threshold {
                let message = "step '\(timing.step)' took \(String(format: "%.2f", timing.durationMs))ms, exceeding perStepTimeoutMs=\(options.perStepTimeoutMs)ms"
                warnings.append(message)
                failures.append(ApplyFailure(
                    code: "per_step_timeout_exceeded",
                    step: timing.step,
                    message: message
                ))
            }
        }

        timings.append(StepTiming(step: "total", durationMs: total.elapsedMs))
        return ApplyResult(
            workspaceRef: workspaceRef,
            surfaceRefs: surfaceRefs,
            paneRefs: paneRefs,
            timings: timings,
            warnings: warnings,
            failures: failures,
            companionDiagnostics: companionDiagnostics
        )
    }

    // MARK: - Apply in place

    /// Replace the content of an existing workspace with `plan`. Used by
    /// `c11 restore --in-place` to avoid the "run restore twice, get two
    /// duplicate workspaces" footgun.
    ///
    /// Implementation strategy: validate the plan, then apply it (which
    /// creates a new workspace) *before* closing the target, and close the
    /// target only once the replacement is in place. This ordering:
    ///
    /// - Avoids `TabManager.closeWorkspace`'s `tabs.count > 1` guard
    ///   silently no-op'ing on single-workspace windows (there are always
    ///   at least two tabs at the moment we call `closeWorkspace(existing)`
    ///   because `apply` just added the replacement).
    /// - Makes a failed apply non-destructive: if `apply` returns an empty
    ///   `workspaceRef` (validation failure, `addWorkspace` trouble), the
    ///   old workspace is left intact and the operator is not stranded.
    ///
    /// **UUID changes.** The returned `workspaceRef` is the new workspace's
    /// ref, not the original `existingWorkspaceId`. Callers driving
    /// scripting should re-read the ref from the result; operators doing
    /// interactive restore see their existing workspace's tab replaced by
    /// a new one. A `workspace_uuid_changed` warning is surfaced on
    /// `ApplyResult.warnings` so scripted consumers notice in the same
    /// channel as other pre-apply warnings. Preserving the original UUID
    /// + tab position is noted as a follow-up (F4) rather than attempted
    /// here.
    ///
    /// Returns a failure-populated `ApplyResult` (with `workspaceRef = ""`)
    /// when `existingWorkspaceId` does not resolve. Callers should inspect
    /// `failures` for the `invalid_params` code before consuming refs.
    static func applyToExistingWorkspace(
        _ plan: WorkspaceApplyPlan,
        options: ApplyOptions = ApplyOptions(),
        dependencies: WorkspaceLayoutExecutorDependencies,
        existingWorkspaceId: UUID
    ) -> ApplyResult {
        // Step 1: validation short-circuits before we touch any workspace
        // state. Same semantics as `apply`.
        if let failure = validate(plan: plan) {
            return ApplyResult(
                workspaceRef: "",
                surfaceRefs: [:],
                paneRefs: [:],
                timings: [],
                warnings: [failure.message],
                failures: [failure]
            )
        }
        // Step 2: resolve the target. A missing id is a user/scripting
        // mistake, not a partial failure: surface it as `invalid_params`
        // so the v2 handler can map to the right socket error code.
        guard let existing = dependencies.workspaceManager.workspaces.first(where: { $0.id == existingWorkspaceId }) else {
            let failure = ApplyFailure(
                code: "invalid_params",
                step: "validate",
                message: "workspace id '\(existingWorkspaceId.uuidString)' does not match any open workspace"
            )
            return ApplyResult(
                workspaceRef: "",
                surfaceRefs: [:],
                paneRefs: [:],
                timings: [],
                warnings: [failure.message],
                failures: [failure]
            )
        }
        // C11-761: only the socket gets here, and it may not close a page its program holds.
        if OperatorOnlyBrowsers.shared.held(closing: Set(existing.panels.keys)) != nil {
            return ApplyResult(
                workspaceRef: "",
                surfaceRefs: [:],
                paneRefs: [:],
                timings: [],
                warnings: [OperatorOnlyHold.refusalMessage],
                failures: [ApplyFailure(code: OperatorOnlyHold.errorCode, step: "validate", message: OperatorOnlyHold.refusalMessage)]
            )
        }
        // Step 3: apply first, then close. Apply adds the replacement
        // workspace before we touch the old one; close only runs if
        // apply produced a usable workspace.
        var result = apply(plan, options: options, dependencies: dependencies)
        if !result.workspaceRef.isEmpty {
            dependencies.workspaceManager.closeWorkspace(existing)
            // Scripted consumers consume `workspaceRef` directly; the
            // UUID change is otherwise invisible until a follow-up
            // restore fails. Surface it as a warning so callers can log
            // the original id alongside the new one (F4 preserves UUID).
            let note = "workspace_uuid_changed: in_place restore minted a new workspace UUID; original id \(existingWorkspaceId.uuidString) closed"
            result.warnings.insert(note, at: 0)
        }
        return result
    }

    // MARK: - Color resolution

    /// Resolves a color string (hex or named palette entry) to a normalized hex.
    /// Returns nil if the string is neither a valid 6-digit hex nor a known palette name.
    nonisolated static func resolveColorToHex(
        _ value: String,
        defaults: UserDefaults = .standard
    ) -> String? {
        if let hex = WorkspaceColorSettings.normalizedHex(value) {
            return hex
        }
        let lower = value.lowercased()
        let palette = WorkspaceColorSettings.defaultPaletteWithOverrides(defaults: defaults)
        if let entry = palette.first(where: { $0.name.lowercased() == lower }) {
            return entry.hex
        }
        return nil
    }

    // MARK: - Plan validation

    /// Plan schema versions this executor understands. Bumping the format
    /// (new required fields, breaking semantics) adds a version here and
    /// at the same time updates callers that emit plans (Blueprint parser,
    /// Snapshot reader). Phase 0 ships only version 1.
    nonisolated static let supportedPlanVersions: Set<Int> = [1]

    /// Hand-written blueprints historically skipped invalid workspace keys.
    /// Apply independently so one rejected value (including a size overflow)
    /// does not roll back the workspace or prevent later valid keys landing.
    nonisolated static func applyWorkspaceMetadata(
        _ entries: [String: PersistedJSONValue],
        write: (String, PersistedJSONValue) throws -> Void
    ) -> [String] {
        var warnings: [String] = []
        for key in entries.keys.sorted() {
            guard let value = entries[key] else { continue }
            do {
                try write(key, value)
            } catch {
                warnings.append(String(format: String(localized: "workspace.apply.metadataSkipped",
                    defaultValue: "Skipped workspace metadata key '%@': %@"),
                    key, WorkspaceMetadataStore.rejectionCategory(error)))
            }
        }
        return warnings
    }

    /// Returns the first validation failure encountered, or `nil` if the plan
    /// is structurally sound. Pure — safe to call off the main actor before
    /// dispatching to `apply(_:options:dependencies:)`. Per review cycle 1 I3,
    /// the v2 socket handler pre-checks via this entry point so validation
    /// never rides the main actor.
    nonisolated static func validate(plan: WorkspaceApplyPlan) -> ApplyFailure? {
        // Schema version (I4b). Unsupported versions short-circuit before
        // we inspect surfaces or the layout tree — a mis-versioned plan has
        // no guarantees about the rest of the shape.
        if !supportedPlanVersions.contains(plan.version) {
            let supported = supportedPlanVersions.sorted()
            return ApplyFailure(
                code: "unsupported_version",
                step: "validate",
                message: "WorkspaceApplyPlan.version=\(plan.version) unsupported (Phase 0 accepts \(supported))"
            )
        }

        // Duplicate surface ids in plan.surfaces.
        var seen = Set<String>()
        for surface in plan.surfaces {
            if !seen.insert(surface.id).inserted {
                return ApplyFailure(
                    code: "duplicate_surface_id",
                    step: "validate",
                    message: "duplicate SurfaceSpec.id '\(surface.id)'"
                )
            }
        }

        // Every id referenced from the layout tree must exist in `surfaces`,
        // and no id may be referenced from more than one PaneSpec (I4d).
        let known = Set(plan.surfaces.map(\.id))
        var referencedIds = Set<String>()
        if let failure = validateLayout(
            plan.layout,
            knownSurfaceIds: known,
            referencedIds: &referencedIds
        ) {
            return failure
        }
        // Every SurfaceSpec must be referenced from the layout tree.
        // Orphan entries otherwise silently vanish — cycle 2 finding
        // (Codex). Sorting keeps the error message deterministic.
        let orphans = known.subtracting(referencedIds).sorted()
        if !orphans.isEmpty {
            return ApplyFailure(
                code: "orphan_surface",
                step: "validate",
                message: "SurfaceSpec id(s) not referenced from layout tree: \(orphans.joined(separator: ","))"
            )
        }
        return nil
    }

    nonisolated private static func validateLayout(
        _ node: LayoutTreeSpec,
        knownSurfaceIds: Set<String>,
        referencedIds: inout Set<String>
    ) -> ApplyFailure? {
        switch node {
        case .pane(let pane):
            if pane.surfaceIds.isEmpty {
                return ApplyFailure(
                    code: "validation_failed",
                    step: "validate",
                    message: "LayoutTreeSpec.pane.surfaceIds must not be empty"
                )
            }
            var paneSeen = Set<String>()
            for surfaceId in pane.surfaceIds {
                if !knownSurfaceIds.contains(surfaceId) {
                    return ApplyFailure(
                        code: "unknown_surface_ref",
                        step: "validate",
                        message: "LayoutTreeSpec references unknown surface id '\(surfaceId)'"
                    )
                }
                if !paneSeen.insert(surfaceId).inserted {
                    return ApplyFailure(
                        code: "duplicate_surface_reference",
                        step: "validate",
                        message: "LayoutTreeSpec.pane.surfaceIds contains '\(surfaceId)' twice in the same pane"
                    )
                }
                if !referencedIds.insert(surfaceId).inserted {
                    return ApplyFailure(
                        code: "duplicate_surface_reference",
                        step: "validate",
                        message: "surface id '\(surfaceId)' referenced by more than one pane"
                    )
                }
            }
            if let idx = pane.selectedIndex, idx < 0 || idx >= pane.surfaceIds.count {
                return ApplyFailure(
                    code: "validation_failed",
                    step: "validate",
                    message: "PaneSpec.selectedIndex=\(idx) out of range for \(pane.surfaceIds.count) surfaces"
                )
            }
            return nil
        case .split(let split):
            if let failure = validateLayout(
                split.first,
                knownSurfaceIds: knownSurfaceIds,
                referencedIds: &referencedIds
            ) {
                return failure
            }
            if let failure = validateLayout(
                split.second,
                knownSurfaceIds: knownSurfaceIds,
                referencedIds: &referencedIds
            ) {
                return failure
            }
            return nil
        }
    }

    // MARK: - Layout walk

    /// Anchor passed into `materialize`. Either the workspace's seed terminal
    /// panel (at the root call), or the panel returned by a `newXSplit` that
    /// introduced the current subtree.
    fileprivate enum AnchorPanel {
        /// The seed `TerminalPanel` created by `TabManager.addWorkspace`. If
        /// the subtree's first leaf is not a terminal, the walker replaces it
        /// with the target kind in the same pane and closes the seed.
        case seedTerminal(TerminalPanel)
        /// A panel returned by `newXSplit`. Type is matched to the first leaf
        /// of the subtree by construction — no replacement needed.
        case anyExisting(panelId: UUID, kind: PanelSpecKind)

        var panelId: UUID {
            switch self {
            case .seedTerminal(let panel): return panel.id
            case .anyExisting(let panelId, _): return panelId
            }
        }

        var kind: PanelSpecKind {
            switch self {
            case .seedTerminal: return .terminal
            case .anyExisting(_, let kind): return kind
            }
        }
    }

    /// Mutable walk state — threaded through the DFS traversal so individual
    /// method signatures stay small. `planSurfaceIdToPanelId` is the output
    /// used by commits 5-6 to write metadata and mint refs.
    @MainActor
    fileprivate struct WalkState {
        let workspace: Workspace
        let surfacesById: [String: PanelSpec]
        var warnings: [String]
        var failures: [ApplyFailure]
        var timings: [StepTiming]
        /// plan-local SurfaceSpec.id → live panel UUID. Populated as surfaces
        /// materialize. Commits 5-6 consume this for metadata writes and
        /// ref assembly.
        var planSurfaceIdToPanelId: [String: UUID] = [:]
        /// Split-index counter used for step timing labels.
        var splitIndex: Int = 0
        /// B-IM2: mirror of ApplyOptions.select — gates bonsplit tab selection
        /// so background applies (select: false) never steal focus mid-tree.
        let selectAllowed: Bool
        /// Claude-P5: tracks which pane UUIDs have already had paneMetadata
        /// written so a second tab-stacked surface declaring paneMetadata
        /// produces a visible warning instead of silently overwriting.
        var panesWithMetadataWritten: Set<UUID> = []

        /// Materialize `node` into `paneId`. Top-down: at a split node the
        /// walker splits the **current pane** into two sibling panes (first
        /// stays in the original pane with the inbound anchor, second
        /// inhabits a newly-minted pane), then recurses into each subtree
        /// with its own pane context. Leaves populate their target pane with
        /// the spec'd surfaces, replacing the anchor if kind doesn't match.
        ///
        /// This mirrors `Workspace.restoreSessionLayoutNode` — the proven
        /// top-down pattern the Snapshot restore path uses, which composes
        /// correctly against bonsplit's leaf-only `splitPane` API.
        mutating func materialize(
            _ node: LayoutTreeSpec,
            intoPane paneId: PaneID,
            anchor: AnchorPanel
        ) {
            switch node {
            case .pane(let paneSpec):
                materializePane(paneSpec, intoPane: paneId, anchor: anchor)
            case .split(let splitSpec):
                materializeSplit(splitSpec, intoPane: paneId, anchor: anchor)
            }
        }

        /// C11H-365 (L4): an anchor is reused only for a leaf of its kind on
        /// its machine. The seed terminal is on this Mac, so a linked
        /// machine's terminal replaces it rather than restoring as local.
        private func anchorFits(_ anchor: AnchorPanel, _ spec: PanelSpec) -> Bool {
            guard anchor.kind == spec.kind else { return false }
            guard spec.kind == .terminal else { return true }
            let anchorMachine = (workspace.panels[anchor.panelId] as? TerminalPanel)?.hcRemoteTarget?.machine
            return anchorMachine == spec.machine
        }

        private mutating func materializePane(
            _ areaSpec: LayoutTreeSpec.AreaSpec,
            intoPane paneId: PaneID,
            anchor: AnchorPanel
        ) {
            guard let firstSurfaceId = areaSpec.surfaceIds.first,
                  let firstSurface = surfacesById[firstSurfaceId] else {
                failures.append(ApplyFailure(
                    code: "validation_failed",
                    step: "layout.walk",
                    message: "PaneSpec with no surfaces reached the walker"
                ))
                return
            }

            let leafClock = StepClock()
            let firstPanelId: UUID
            if anchorFits(anchor, firstSurface) {
                firstPanelId = anchor.panelId
                // Anchor reuse cannot honor an explicit workingDirectory —
                // either the seed already launched with the workspace cwd
                // (seedTerminal case), or the panel was created by a split
                // primitive in the enclosing materializeSplit and its cwd
                // is already baked in (anyExisting case). Emit a typed
                // warning so callers see the cwd didn't apply, matching
                // review cycle 1 I1.
                if let cwd = firstSurface.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !cwd.isEmpty,
                   case .seedTerminal = anchor {
                    reportWorkingDirectoryNotApplicable(
                        firstSurface,
                        context: "seed terminal reuse (cwd fixed at workspace creation)"
                    )
                }
            } else {
                // Kind mismatch: replace the anchor with the target kind in
                // the same pane, then close the old anchor. This handles the
                // root case (plan's first leaf is browser/markdown) and any
                // nested case where the anchor inherited from the enclosing
                // split disagrees with this leaf's kind.
                guard let replacement = createSurface(
                    firstSurface,
                    inPane: paneId,
                    focus: false
                ) else {
                    failures.append(creationFailure(firstSurface, ApplyFailure(
                        code: "surface_create_failed",
                        step: "surface[\(firstSurface.id)].create",
                        message: "failed to replace anchor with \(firstSurface.kind.rawValue) surface"
                    )))
                    return
                }
                firstPanelId = replacement
                _ = workspace.closePanel(anchor.panelId, force: true)
            }
            timings.append(StepTiming(
                step: "surface[\(firstSurface.id)].create",
                durationMs: leafClock.elapsedMs
            ))
            planSurfaceIdToPanelId[firstSurface.id] = firstPanelId

            // Apply the first surface's title via the canonical setter so
            // SurfaceMetadataStore["title"] stays in sync. Description and
            // the rest of surface + pane metadata land immediately after,
            // during creation (no post-hoc socket loop).
            if let title = firstSurface.title {
                workspace.setPanelCustomTitle(panelId: firstPanelId, title: title)
            }
            writeSurfaceMetadata(firstSurface, panelId: firstPanelId)

            // Additional surfaces in the same pane (tab-stacked).
            for additionalSurfaceId in areaSpec.surfaceIds.dropFirst() {
                guard let spec = surfacesById[additionalSurfaceId] else { continue }
                let addClock = StepClock()
                guard let newPanelId = createSurface(spec, inPane: paneId, focus: false) else {
                    failures.append(creationFailure(spec, ApplyFailure(
                        code: "surface_create_failed",
                        step: "surface[\(spec.id)].create",
                        message: "failed to add \(spec.kind.rawValue) surface to pane"
                    )))
                    continue
                }
                timings.append(StepTiming(
                    step: "surface[\(spec.id)].create",
                    durationMs: addClock.elapsedMs
                ))
                planSurfaceIdToPanelId[spec.id] = newPanelId
                if let title = spec.title {
                    workspace.setPanelCustomTitle(panelId: newPanelId, title: title)
                }
                writeSurfaceMetadata(spec, panelId: newPanelId)
            }

            // Apply selectedIndex. Only when selectAllowed (B-IM2): background
            // applies (select: false) must not steal bonsplit tab focus.
            if selectAllowed,
               let selectedIndex = areaSpec.selectedIndex,
               selectedIndex >= 0,
               selectedIndex < areaSpec.surfaceIds.count {
                let selectedSurfaceId = areaSpec.surfaceIds[selectedIndex]
                if let selectedPanelId = planSurfaceIdToPanelId[selectedSurfaceId],
                   let selectedBonsplitTabId = workspace.bonsplitTabIdFromTabId(selectedPanelId) {
                    workspace.bonsplitController.selectTab(selectedBonsplitTabId)
                }
            }
        }

        private mutating func materializeSplit(
            _ splitSpec: LayoutTreeSpec.SplitSpec,
            intoPane paneId: PaneID,
            anchor: AnchorPanel
        ) {
            // Pick the right split primitive based on `split.second`'s first
            // leaf so the newly-minted pane is seeded with a panel of the
            // correct kind. If second's leaf is terminal we use
            // newTerminalSplit; browser uses newBrowserSplit; markdown uses
            // newMarkdownSplit. This saves a replace-in-new-pane round-trip
            // when the second subtree's first leaf matches the split's seed.
            guard let secondFirstSurfaceId = firstLeafSurfaceId(splitSpec.second),
                  let secondFirstSurface = surfacesById[secondFirstSurfaceId] else {
                failures.append(ApplyFailure(
                    code: "validation_failed",
                    step: "layout.walk",
                    message: "split's second subtree has no discoverable first surface"
                ))
                // Best-effort: populate first in the current pane, drop second.
                materialize(splitSpec.first, intoPane: paneId, anchor: anchor)
                return
            }

            let orientation: SplitOrientation = splitSpec.orientation == .vertical
                ? .vertical
                : .horizontal
            let label = splitIndex
            splitIndex += 1
            let splitClock = StepClock()
            let newPanelId = splitFromPanel(
                anchor.panelId,
                orientation: orientation,
                spec: secondFirstSurface
            )
            timings.append(StepTiming(
                step: "layout.split[\(label)].create",
                durationMs: splitClock.elapsedMs
            ))

            guard let newPanelId,
                  let newPaneId = workspace.paneIdForPanel(newPanelId) else {
                failures.append(creationFailure(secondFirstSurface, ApplyFailure(
                    code: "split_failed",
                    step: "layout.split[\(label)].create",
                    message: "newXSplit rejected split from panel for \(secondFirstSurface.kind.rawValue)"
                )))
                // Best-effort: populate first in the current pane, drop second.
                materialize(splitSpec.first, intoPane: paneId, anchor: anchor)
                return
            }

            // Recurse:
            //   first → current pane, inherits the inbound anchor
            //   second → newly-minted pane, anchored on the split primitive's new panel
            materialize(splitSpec.first, intoPane: paneId, anchor: anchor)
            materialize(
                splitSpec.second,
                intoPane: newPaneId,
                anchor: .anyExisting(panelId: newPanelId, kind: secondFirstSurface.kind)
            )
        }

        /// C11H-396: a terminal leaf refused up front (its machine's routed
        /// link is unusable) reports that refusal's code and message, the
        /// ones `--on` gives; any other failure keeps `fallback`.
        private func creationFailure(_ spec: PanelSpec, _ fallback: ApplyFailure) -> ApplyFailure {
            guard spec.kind == .terminal, let refusal = workspace.lastHCRemoteRefusal else { return fallback }
            return ApplyFailure(code: refusal.code, step: fallback.step, message: refusal.message)
        }

        /// Dispatch to the right `Workspace.newXSplit` primitive. Always
        /// passes `focus: false` — the executor does not steal focus per
        /// CLAUDE.md socket focus policy. Terminal splits honor
        /// `spec.workingDirectory` via the overload added in R3 of the
        /// review cycle 1 rework.
        private mutating func splitFromPanel(
            _ panelId: UUID,
            orientation: SplitOrientation,
            spec: PanelSpec
        ) -> UUID? {
            switch spec.kind {
            case .terminal:
                return workspace.newTerminalSplit(
                    from: panelId,
                    orientation: orientation,
                    insertFirst: false,
                    focus: false,
                    workingDirectory: spec.workingDirectory,
                    machine: WorkspaceLayoutExecutor.machineRequest(for: spec)
                )?.id
            case .browser:
                if spec.workingDirectory != nil {
                    reportWorkingDirectoryNotApplicable(spec, context: "browser split")
                }
                let url = spec.url.flatMap { URL(string: $0) }
                return workspace.newBrowserSplit(
                    from: panelId,
                    orientation: orientation,
                    insertFirst: false,
                    url: url,
                    focus: false,
                    pendingHibernate: WorkspaceLayoutExecutor.specRequestsHibernated(spec)
                )?.id
            case .markdown:
                if spec.workingDirectory != nil {
                    reportWorkingDirectoryNotApplicable(spec, context: "markdown split")
                }
                return workspace.newMarkdownSplit(
                    from: panelId,
                    orientation: orientation,
                    insertFirst: false,
                    filePath: spec.filePath,
                    focus: false
                )?.id
            }
        }

        /// Emit a typed ApplyFailure when a caller sets
        /// `SurfaceSpec.workingDirectory` on a path that cannot honor it
        /// (browser/markdown creation, or reusing a seed terminal whose
        /// shell has already launched). Keeps cwd loss non-silent per
        /// review cycle 1 I1.
        mutating func reportWorkingDirectoryNotApplicable(
            _ spec: PanelSpec,
            context: String
        ) {
            let cwd = spec.workingDirectory ?? ""
            let message = "surface[\(spec.id)] workingDirectory='\(cwd)' ignored: \(context) path does not accept an explicit cwd"
            warnings.append(message)
            failures.append(ApplyFailure(
                code: "working_directory_not_applied",
                step: "surface[\(spec.id)].create",
                message: message
            ))
        }

        /// Apply `spec.description`, the rest of `spec.metadata`, and
        /// `spec.paneMetadata` for a just-created surface. Writes happen
        /// during creation (not post-hoc), all with source `.explicit`.
        /// The `mailbox.*` namespace in pane metadata is enforced
        /// strings-only per docs/c11-13-cmux-37-alignment.md.
        mutating func writeSurfaceMetadata(_ spec: PanelSpec, panelId: UUID) {
            let surfaceClock = StepClock()
            let workspaceId = workspace.id

            // Surface description — reserved key validated by the store.
            if let raw = spec.description?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty {
                do {
                    _ = try PanelMetadataStore.shared.setMetadata(
                        workspaceId: workspaceId,
                        surfaceId: panelId,
                        partial: ["description": raw],
                        mode: .merge,
                        source: .explicit
                    )
                } catch {
                    let message = "surface[\(spec.id)] description write failed: \(error)"
                    warnings.append(message)
                    failures.append(ApplyFailure(
                        code: "metadata_write_failed",
                        step: "metadata.surface[\(spec.id)].write",
                        message: message
                    ))
                }
            }

            // Rest of surface metadata. title/description collisions with
            // the dedicated setters above emit a `metadata_override` warning
            // but the explicit metadata value still wins (it's written last
            // with merge mode + explicit source).
            if let metadata = spec.metadata, !metadata.isEmpty {
                for (key, value) in metadata {
                    if key == "title", spec.title != nil {
                        let msg = "surface[\(spec.id)] sets both SurfaceSpec.title and metadata[\"title\"]; metadata value wins"
                        warnings.append(msg)
                        failures.append(ApplyFailure(
                            code: "metadata_override",
                            step: "metadata.surface[\(spec.id)].write",
                            message: msg
                        ))
                    }
                    if key == "description", spec.description != nil {
                        let msg = "surface[\(spec.id)] sets both SurfaceSpec.description and metadata[\"description\"]; metadata value wins"
                        warnings.append(msg)
                        failures.append(ApplyFailure(
                            code: "metadata_override",
                            step: "metadata.surface[\(spec.id)].write",
                            message: msg
                        ))
                    }
                    let decoded = PersistedMetadataBridge.decodeValues([key: value])
                    // A blueprint's model records what the launch asked for, not what
                    // is running: launch-stamp tier, so a detected or agent-declared
                    // model outranks it.
                    let isLaunchModel = key == MetadataKey.model || key == MetadataKey.modelLabel
                    do {
                        _ = try PanelMetadataStore.shared.setMetadata(
                            workspaceId: workspaceId,
                            surfaceId: panelId,
                            partial: decoded,
                            mode: .merge,
                            source: isLaunchModel ? .heuristic : .explicit
                        )
                    } catch {
                        let message = "surface[\(spec.id)] metadata[\"\(key)\"] write failed: \(error)"
                        warnings.append(message)
                        failures.append(ApplyFailure(
                            code: "metadata_write_failed",
                            step: "metadata.surface[\(spec.id)].write",
                            message: message
                        ))
                    }
                }
            }
            // A blueprint's tab icon / color land in the store; paint them.
            if spec.metadata?[MetadataKey.icon] != nil {
                workspace.syncPanelIconFromMetadata(panelId: panelId)
            }
            if spec.metadata?[MetadataKey.color] != nil {
                workspace.syncPanelColorFromMetadata(panelId: panelId)
            }
            timings.append(StepTiming(
                step: "metadata.surface[\(spec.id)].write",
                durationMs: surfaceClock.elapsedMs
            ))

            // Pane metadata. mailbox.* is strings-only in v1.
            guard let paneMetadata = spec.paneMetadata, !paneMetadata.isEmpty else {
                return
            }
            let paneClock = StepClock()
            guard let paneId = workspace.paneIdForPanel(panelId) else {
                let message = "surface[\(spec.id)] pane metadata skipped: no bonsplit pane resolved for panel"
                warnings.append(message)
                failures.append(ApplyFailure(
                    code: "metadata_write_failed",
                    step: "metadata.pane[\(spec.id)].write",
                    message: message
                ))
                return
            }
            let paneUUID = paneId.id
            // Claude-P5: multi-tab panes share one bonsplit pane; writing
            // paneMetadata from a non-first surface overwrites the first
            // surface's keys. Detect and warn so Blueprint authors see the
            // collision instead of losing data silently.
            if panesWithMetadataWritten.contains(paneUUID) {
                let message = "surface[\(spec.id)] paneMetadata skipped: pane already received metadata from the first surface in this tab group (multi-tab pane collision)"
                warnings.append(message)
                failures.append(ApplyFailure(
                    code: "pane_metadata_collision",
                    step: "metadata.pane[\(spec.id)].write",
                    message: message
                ))
                return
            }
            for (key, value) in paneMetadata {
                if key.hasPrefix("mailbox."), case .string = value {
                    // string — OK
                } else if key.hasPrefix("mailbox.") {
                    let message = "surface[\(spec.id)] pane metadata[\"\(key)\"] dropped: mailbox.* values must be strings in v1"
                    warnings.append(message)
                    failures.append(ApplyFailure(
                        code: "mailbox_non_string_value",
                        step: "metadata.pane[\(spec.id)].write",
                        message: message
                    ))
                    continue
                }
                let decoded = PersistedMetadataBridge.decodeValues([key: value])
                do {
                    _ = try AreaMetadataStore.shared.setMetadata(
                        workspaceId: workspaceId,
                        paneId: paneUUID,
                        partial: decoded,
                        mode: .merge,
                        source: .explicit
                    )
                } catch {
                    let message = "surface[\(spec.id)] pane metadata[\"\(key)\"] write failed: \(error)"
                    warnings.append(message)
                    failures.append(ApplyFailure(
                        code: "metadata_write_failed",
                        step: "metadata.pane[\(spec.id)].write",
                        message: message
                    ))
                }
            }
            panesWithMetadataWritten.insert(paneUUID)
            timings.append(StepTiming(
                step: "metadata.pane[\(spec.id)].write",
                durationMs: paneClock.elapsedMs
            ))
        }

        /// Create an in-pane surface of the right kind. Returns the new
        /// panel id. `focus: false` always. Terminal honors
        /// `spec.workingDirectory` via `newTerminalSurface(inPane:workingDirectory:)`;
        /// browser/markdown cannot accept cwd and emit a typed
        /// `working_directory_not_applied` failure when one is declared
        /// (cycle 2: R3 left this in-pane path silent; split path was
        /// already covered).
        private mutating func createSurface(
            _ spec: PanelSpec,
            inPane paneId: PaneID,
            focus: Bool
        ) -> UUID? {
            switch spec.kind {
            case .terminal:
                return workspace.newTerminalSurface(
                    inPane: paneId,
                    focus: focus,
                    workingDirectory: spec.workingDirectory,
                    machine: WorkspaceLayoutExecutor.machineRequest(for: spec)
                )?.id
            case .browser:
                if spec.workingDirectory != nil {
                    reportWorkingDirectoryNotApplicable(spec, context: "browser in-pane creation")
                }
                let url = spec.url.flatMap { URL(string: $0) }
                return workspace.newBrowserSurface(
                    inPane: paneId,
                    url: url,
                    focus: focus,
                    pendingHibernate: WorkspaceLayoutExecutor.specRequestsHibernated(spec)
                )?.id
            case .markdown:
                if spec.workingDirectory != nil {
                    reportWorkingDirectoryNotApplicable(spec, context: "markdown in-pane creation")
                }
                return workspace.newMarkdownPanel(
                    inPane: paneId,
                    filePath: spec.filePath,
                    focus: focus
                )?.id
            }
        }
    }

    /// Find the first leaf's first surface id in a subtree. Returns nil only
    /// when the tree is malformed (pre-validated away before this is called,
    /// but the nil branch keeps the call site total).
    fileprivate nonisolated static func firstLeafSurfaceId(_ node: LayoutTreeSpec) -> String? {
        switch node {
        case .pane(let pane): return pane.surfaceIds.first
        case .split(let split): return firstLeafSurfaceId(split.first)
        }
    }

    /// Every leaf's surface ids, in layout order.
    fileprivate nonisolated static func leafSurfaceIds(_ node: LayoutTreeSpec) -> [String] {
        switch node {
        case .pane(let pane): return pane.surfaceIds
        case .split(let split): return leafSurfaceIds(split.first) + leafSurfaceIds(split.second)
        }
    }

    /// C11H-396: the plan's terminal leaves refused up front, in layout
    /// order. Each one's machine has a routed link c11 won't use, so it is
    /// reported as `--on` reports it (`machine_link_unusable`) and never made.
    static func refusedRemoteLeaves(_ plan: WorkspaceApplyPlan,
                                    unusable: Set<String>) -> [(surfaceId: String, failure: ApplyFailure)] {
        let specs = Dictionary(plan.surfaces.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return leafSurfaceIds(plan.layout).compactMap { id -> (surfaceId: String, failure: ApplyFailure)? in
            guard let spec = specs[id] else { return nil }
            let request = machineRequest(for: spec)
            let target = HCMachineTarget.placement(request: request, explicitCwd: spec.workingDirectory, source: nil)
            guard let refusal = Workspace.hcRemoteRefusal(request, target: target, unusable: unusable) else { return nil }
            return (id, ApplyFailure(code: refusal.code, step: "surface[\(id)].create", message: refusal.message))
        }
    }

    /// C11H-396: `node` without the surfaces in `ids`. An area left with
    /// none goes, and a split left with one side becomes that side; nil when
    /// nothing is left. An area's selected tab keeps its selection.
    nonisolated static func pruned(_ node: LayoutTreeSpec, removing ids: Set<String>) -> LayoutTreeSpec? {
        switch node {
        case .pane(let area):
            let kept = area.surfaceIds.filter { !ids.contains($0) }
            guard !kept.isEmpty else { return nil }
            let selected = area.selectedIndex.flatMap { index in
                area.surfaceIds.indices.contains(index) ? kept.firstIndex(of: area.surfaceIds[index]) : nil
            }
            return .pane(LayoutTreeSpec.AreaSpec(surfaceIds: kept, selectedIndex: selected))
        case .split(let split):
            switch (pruned(split.first, removing: ids), pruned(split.second, removing: ids)) {
            case let (first?, second?):
                return .split(LayoutTreeSpec.SplitSpec(orientation: split.orientation,
                                                       dividerPosition: split.dividerPosition,
                                                       first: first, second: second))
            case let (only?, nil), let (nil, only?):
                return only
            case (nil, nil):
                return nil
            }
        }
    }

    // MARK: - Divider positions

    /// Bonsplit enforces its own divider bounds (hard-clamped inside
    /// `setDividerPosition`). Plan schema allows `0...1`; the executor
    /// reports a typed warning when the plan's value falls outside this
    /// window so the fidelity loss is visible to Phase 1 Snapshot and
    /// Phase 2 Blueprint authors — cycle 2 IM3.
    private static let bonsplitDividerFloor: Double = 0.1
    private static let bonsplitDividerCeiling: Double = 0.9

    /// Walk plan tree and live bonsplit tree in lockstep, applying each
    /// plan-side `dividerPosition`. Same shape as
    /// `Workspace.applySessionDividerPositions` — plan tree replaces the
    /// session snapshot side.
    ///
    /// Returns any `ApplyFailure` records produced when the plan and live
    /// trees disagree on shape (plan expected a split but live has a pane,
    /// or vice versa), or when a plan-side `dividerPosition` was outside
    /// bonsplit's acceptable `0.1...0.9` clamp. Pane-vs-pane is a
    /// legitimate no-op (no dividers to apply), not a failure.
    private static func applyDividerPositions(
        planNode: LayoutTreeSpec,
        liveNode: ExternalTreeNode,
        workspace: Workspace,
        path: String = "layout"
    ) -> [ApplyFailure] {
        switch (planNode, liveNode) {
        case (.split(let planSplit), .split(let liveSplit)):
            var out: [ApplyFailure] = []
            if let splitID = UUID(uuidString: liveSplit.id) {
                let requested = planSplit.dividerPosition
                let clamped = min(max(requested, bonsplitDividerFloor), bonsplitDividerCeiling)
                if abs(requested - clamped) > 0.0001 {
                    out.append(ApplyFailure(
                        code: "divider_clamped",
                        step: "\(path).dividerPosition",
                        message: "plan dividerPosition=\(requested) at \(path) clamped to bonsplit's acceptable range [\(bonsplitDividerFloor), \(bonsplitDividerCeiling)] (applied \(clamped))"
                    ))
                }
                _ = workspace.bonsplitController.setDividerPosition(
                    CGFloat(clamped),
                    forSplit: splitID,
                    fromExternal: true
                )
            }
            out.append(contentsOf: applyDividerPositions(
                planNode: planSplit.first,
                liveNode: liveSplit.first,
                workspace: workspace,
                path: "\(path).first"
            ))
            out.append(contentsOf: applyDividerPositions(
                planNode: planSplit.second,
                liveNode: liveSplit.second,
                workspace: workspace,
                path: "\(path).second"
            ))
            return out
        case (.split, .pane):
            return [ApplyFailure(
                code: "divider_apply_failed",
                step: "\(path).dividerPosition",
                message: "plan/live tree shape mismatch at \(path); plan expected split, live has pane — dividerPosition cannot be applied"
            )]
        case (.pane, .split):
            return [ApplyFailure(
                code: "divider_apply_failed",
                step: "\(path).dividerPosition",
                message: "plan/live tree shape mismatch at \(path); plan expected pane, live has split — divider slot is unexpected"
            )]
        case (.pane, .pane):
            return []
        }
    }

    // MARK: - Metadata helpers

    /// Flatten a `[String: PersistedJSONValue]?` surface-metadata blob to
    /// `[String: String]`, keeping only `.string(...)` entries. The
    /// restart-registry contract takes string-valued inputs only —
    /// `terminal_type` and `claude.session_id` are both strings in v1 —
    /// so non-string values (numbers, booleans, arrays, objects) are
    /// silently dropped here rather than surfaced as warnings; a
    /// non-string `terminal_type` would have been caught by
    /// `SurfaceMetadataStore.validateReservedKey` at write time.
    fileprivate nonisolated static func stringMetadata(
        _ metadata: [String: PersistedJSONValue]?
    ) -> [String: String] {
        guard let metadata else { return [:] }
        var out: [String: String] = [:]
        for (key, value) in metadata {
            if case .string(let s) = value {
                out[key] = s
            }
        }
        return out
    }

    /// C11H-365 (L4): where a terminal leaf is created: on its recorded
    /// machine, else this Mac. C11H-396: a new terminal, so a machine whose
    /// routed link is unusable refuses it up front (`.planned`).
    nonisolated static func machineRequest(for spec: PanelSpec) -> HCMachineRequest {
        guard spec.kind == .terminal, let machine = spec.machine, !machine.isEmpty else { return .local }
        return .planned(HCRemoteTarget(machine: machine, cwd: spec.workingDirectory))
    }

    /// C11-25 fix S4+E1: returns `true` when the plan declares
    /// `lifecycle_state == "hibernated"` for `spec`. Browser construction
    /// uses this to skip the initial `WKWebView.load(URLRequest:)` so a
    /// restored hibernated workspace never briefly hits the network for
    /// `spec.url` before being re-hibernated. Returning `false` keeps the
    /// legacy spin-up + `restoreLifecycleStateFromMetadata` fallback for
    /// any panel kind whose construction path doesn't yet honor the flag.
    fileprivate nonisolated static func specRequestsHibernated(_ spec: PanelSpec) -> Bool {
        guard let metadata = spec.metadata,
              case .string(let raw)? = metadata[MetadataKey.lifecycleState] else {
            return false
        }
        return raw == PanelLifecycleState.hibernated.rawValue
    }

    // MARK: - Timing helper

    /// Thin wrapper around `DispatchTime` for timing a step without the
    /// noise of `DispatchTime.now()` arithmetic at every call site. One per
    /// step; read `elapsedMs` when the step ends.
    fileprivate struct StepClock {
        let start: DispatchTime = .now()
        var elapsedMs: Double {
            let ns = DispatchTime.now().uptimeNanoseconds &- start.uptimeNanoseconds
            return Double(ns) / 1_000_000.0
        }
    }
}
