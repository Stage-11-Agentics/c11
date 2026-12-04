import XCTest
import Bonsplit

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

private final class AttentionTestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ value: Value) {
        lock.lock()
        self.value = value
        lock.unlock()
    }
}

@MainActor
final class AttentionModelTests: XCTestCase {
    private let store = PanelMetadataStore.shared

    func testFlagReasonValidationAcceptsExactBoundAndRejectsMalformedReasons() {
        XCTAssertNil(
            PanelMetadataStore.validateReservedKey(
                MetadataKey.flag,
                String(repeating: "x", count: PanelAttentionReason.maxLength)
            )
        )
        for invalid: Any in [
            "",
            " ",
            " leading",
            "trailing ",
            "two\nlines",
            "two\rlines",
            String(repeating: "x", count: PanelAttentionReason.maxLength + 1),
            true,
        ] {
            XCTAssertNotNil(
                PanelMetadataStore.validateReservedKey(MetadataKey.flag, invalid),
                "must reject \(invalid)"
            )
        }
    }

    func testAttentionTransactionIsStickyAtomicAndPreservesFlagEpoch() throws {
        let workspace = UUID()
        let surface = UUID()
        let originalCaller = UUID()
        let revisingCaller = UUID()
        let ownerPanelId = UUID()
        defer { store.removeSurface(workspaceId: workspace, surfaceId: surface) }
        let raisedAt = Date(timeIntervalSince1970: 1_000)

        let raised = try store.mutateAttention(
            workspaceId: workspace,
            surfaceId: surface,
            flag: .raise("Needs review", kind: nil),
            delegation: .delegate(ownerPanelId: ownerPanelId),
            callerPanelId: originalCaller,
            now: raisedAt
        )
        XCTAssertEqual(raised.after.flagReason, "Needs review")
        XCTAssertEqual(raised.after.flagRaisedAt, raisedAt)
        XCTAssertEqual(raised.after.flagCallerPanelId, originalCaller)
        XCTAssertTrue(raised.after.suppressed)
        XCTAssertEqual(raised.after.delegatedBy, ownerPanelId)
        XCTAssertEqual(raised.result.applied[MetadataKey.flag], true)
        XCTAssertEqual(raised.result.applied[MetadataKey.delegated], true)
        let rawMetadata = store.getMetadata(workspaceId: workspace, surfaceId: surface).metadata
        XCTAssertNil(rawMetadata[MetadataKey.delegated], "delegated is a read alias, not a second stored state")
        XCTAssertEqual(rawMetadata[MetadataKey.suppressed] as? Bool, true)
        XCTAssertEqual(rawMetadata[MetadataKey.delegatedBy] as? String, ownerPanelId.uuidString)
        let aliases = store.getMetadata(
            workspaceId: workspace,
            surfaceId: surface,
            keys: [MetadataKey.delegated, MetadataKey.suppressed, MetadataKey.delegatedBy]
        ).metadata
        XCTAssertEqual(aliases[MetadataKey.delegated] as? Bool, true)
        XCTAssertEqual(aliases[MetadataKey.suppressed] as? Bool, true)

        let revised = try store.mutateAttention(
            workspaceId: workspace,
            surfaceId: surface,
            flag: .raise("Needs operator decision", kind: nil),
            callerPanelId: revisingCaller,
            now: Date(timeIntervalSince1970: 2_000)
        )
        XCTAssertEqual(revised.after.flagReason, "Needs operator decision")
        XCTAssertEqual(revised.after.flagRaisedAt, raisedAt)
        XCTAssertEqual(
            revised.after.flagCallerPanelId,
            originalCaller,
            "Reason revisions must retain the caller that opened the active flag epoch"
        )
        XCTAssertTrue(revised.after.suppressed)

        let noOp = try store.mutateAttention(
            workspaceId: workspace,
            surfaceId: surface,
            flag: .raise("Needs operator decision", kind: nil),
            delegation: .delegate(ownerPanelId: ownerPanelId)
        )
        XCTAssertEqual(noOp.result.applied[MetadataKey.flag], false)
        XCTAssertEqual(noOp.result.applied[MetadataKey.delegated], false)

        let lowered = try store.mutateAttention(
            workspaceId: workspace,
            surfaceId: surface,
            flag: .lower,
            now: Date(timeIntervalSince1970: 3_000)
        )
        XCTAssertNil(lowered.after.flagRaisedAt)
        XCTAssertNil(lowered.after.flagCallerPanelId)
        let reraised = try store.mutateAttention(
            workspaceId: workspace,
            surfaceId: surface,
            flag: .raise("New epoch", kind: nil),
            callerPanelId: revisingCaller,
            now: Date(timeIntervalSince1970: 4_000)
        )
        XCTAssertEqual(reraised.after.flagRaisedAt, Date(timeIntervalSince1970: 4_000))
        XCTAssertEqual(reraised.after.flagCallerPanelId, revisingCaller)
        XCTAssertNotEqual(
            TerminalNotificationStore.flagNotificationIdentifier(
                workspaceId: workspace,
                surfaceId: surface,
                flagRaisedAt: raisedAt
            ),
            TerminalNotificationStore.flagNotificationIdentifier(
                workspaceId: workspace,
                surfaceId: surface,
                flagRaisedAt: reraised.after.flagRaisedAt!
            )
        )
    }

    func testNamedFlagSnapshotEditsKeepTheEpochAndLowerRemovesTheKind() throws {
        let workspace = UUID()
        let surface = UUID()
        defer { store.removeSurface(workspaceId: workspace, surfaceId: surface) }
        let raisedAt = Date(timeIntervalSince1970: 1_735_000_000)
        let firstKind = PanelFlagKind(id: "chief-of-staff", name: "Chief of Staff", color: .green, emoji: "🧭")
        let editedKind = PanelFlagKind(id: "chief-of-staff", name: "Chief of Staff", color: .teal, emoji: "🧭")

        let raised = try store.mutateAttention(
            workspaceId: workspace,
            surfaceId: surface,
            flag: .raise("Needs a decision", kind: firstKind),
            now: raisedAt
        )
        XCTAssertEqual(raised.after.flagKind, firstKind)
        XCTAssertEqual(raised.after.flagRaisedAt, raisedAt)
        let storedSnapshot = try XCTUnwrap(
            store.getMetadata(workspaceId: workspace, surfaceId: surface).metadata[MetadataKey.flagKind] as? [String: Any]
        )
        XCTAssertEqual(storedSnapshot["id"] as? String, "chief-of-staff")
        XCTAssertEqual(storedSnapshot["name"] as? String, "Chief of Staff")
        XCTAssertEqual(storedSnapshot["color"] as? String, "green")
        XCTAssertEqual(storedSnapshot["emoji"] as? String, "🧭")

        let revised = try store.mutateAttention(
            workspaceId: workspace,
            surfaceId: surface,
            flag: .raise("Still needs a decision", kind: editedKind),
            now: raisedAt.addingTimeInterval(900)
        )
        XCTAssertEqual(revised.after.flagKind, editedKind)
        XCTAssertEqual(revised.after.flagRaisedAt, raisedAt, "kind and reason edits keep the queue epoch")
        XCTAssertEqual(revised.result.applied[MetadataKey.flagKind], true)

        let lowered = try store.mutateAttention(workspaceId: workspace, surfaceId: surface, flag: .lower)
        XCTAssertNil(lowered.after.flagKind)
        XCTAssertNil(store.getMetadata(workspaceId: workspace, surfaceId: surface).metadata[MetadataKey.flagKind])
    }

    func testFlagKindRegistryKeepsBuiltInsAndPersistsUserKindsInItsStore() throws {
        let suite = "c11-flag-kind-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = PanelFlagKindRegistry(defaults: defaults)

        XCTAssertEqual(registry.kind(id: "chief-of-staff"), PanelFlagKind(
            id: "chief-of-staff", name: "Chief of Staff", color: .green, emoji: nil
        ))
        XCTAssertEqual(registry.kind(id: "merge-issue"), PanelFlagKind(
            id: "merge-issue", name: "Merge Issue", color: .red, emoji: nil
        ))

        let userKind = PanelFlagKind(id: "release-review", name: "Release Review", color: .pink, emoji: "🧪")
        try registry.set(userKind)
        XCTAssertEqual(registry.kind(id: "release-review"), userKind)

        let editedBuiltIn = PanelFlagKind(id: "chief-of-staff", name: "Office of the Chief", color: .teal, emoji: "🧭")
        try registry.set(editedBuiltIn)
        XCTAssertEqual(registry.kind(id: "chief-of-staff"), editedBuiltIn)
        XCTAssertTrue(try registry.remove(id: "chief-of-staff"))
        XCTAssertEqual(registry.kind(id: "chief-of-staff"), PanelFlagKindRegistry.builtIns.first { $0.id == "chief-of-staff" })

        XCTAssertTrue(try registry.remove(id: "release-review"))
        XCTAssertNil(registry.kind(id: "release-review"))
        XCTAssertFalse(try registry.remove(id: "missing-kind"))
        XCTAssertFalse(PanelFlagKind.isValidSlug("Release Review"))
    }

    func testDelegationAdoptsLegacySuppressionAndTransfersToTheLatestCaller() throws {
        let workspace = UUID()
        let surface = UUID()
        let firstOwner = UUID()
        let nextOwner = UUID()
        defer { store.removeSurface(workspaceId: workspace, surfaceId: surface) }

        _ = try store.mutateAttention(
            workspaceId: workspace,
            surfaceId: surface,
            delegation: .delegate(ownerPanelId: nil)
        )
        let adopted = try store.mutateAttention(
            workspaceId: workspace,
            surfaceId: surface,
            delegation: .delegate(ownerPanelId: firstOwner)
        )
        XCTAssertTrue(adopted.result.applied[MetadataKey.delegated] == true)
        XCTAssertNil(adopted.before.delegatedBy)
        XCTAssertEqual(adopted.after.delegatedBy, firstOwner)

        let transferred = try store.mutateAttention(
            workspaceId: workspace,
            surfaceId: surface,
            delegation: .delegate(ownerPanelId: nextOwner)
        )
        XCTAssertTrue(transferred.result.applied[MetadataKey.delegated] == true)
        XCTAssertEqual(transferred.before.delegatedBy, firstOwner)
        XCTAssertEqual(transferred.after.delegatedBy, nextOwner)
        XCTAssertEqual(transferred.result.priorValues[MetadataKey.delegatedBy] as? String, firstOwner.uuidString)
    }

    func testDelegationPolicyRejectsSelfAndPreservesLegacyOwnerlessSuppression() {
        let panel = UUID()
        XCTAssertTrue(PanelAttentionDelegationPolicy.isSelfDelegation(
            callerPanelId: panel,
            targetPanelId: panel
        ))
        XCTAssertFalse(PanelAttentionDelegationPolicy.isSelfDelegation(
            callerPanelId: nil,
            targetPanelId: panel
        ))
        XCTAssertTrue(PanelAttentionDelegationPolicy.requiresCaller(
            actor: .agent,
            callerPanelId: nil,
            isLegacyOwnerlessSuppression: false
        ))
        XCTAssertFalse(PanelAttentionDelegationPolicy.requiresCaller(
            actor: .agent,
            callerPanelId: nil,
            isLegacyOwnerlessSuppression: true
        ))
        XCTAssertFalse(PanelAttentionDelegationPolicy.requiresCaller(
            actor: .operator,
            callerPanelId: nil,
            isLegacyOwnerlessSuppression: false
        ))
    }

    func testDelegateDepthCountsConsecutiveDelegateHops() {
        let root = UUID(), first = UUID(), second = UUID(), third = UUID(), legacy = UUID()
        let owners: [UUID: UUID?] = [
            first: .some(root),
            second: .some(first),
            third: .some(second),
            legacy: UUID?.none,
        ]
        XCTAssertEqual(DelegateLineage.depth(of: root, owners: owners), 0, "the owner is not a delegate")
        XCTAssertEqual(DelegateLineage.depth(of: first, owners: owners), 1)
        XCTAssertEqual(DelegateLineage.depth(of: second, owners: owners), 2)
        XCTAssertEqual(DelegateLineage.depth(of: third, owners: owners), 3, "true depth beyond the two drawn lines")
        XCTAssertEqual(DelegateLineage.depth(of: legacy, owners: owners), 1, "a legacy ownerless delegate is one hop")
        XCTAssertEqual(DelegateLineage.depth(of: UUID(), owners: owners), 0)
    }

    func testDelegateDepthStopsAtAnOwnerThatIsNotADelegate() {
        let normal = UUID(), delegateOfNormal = UUID(), childOfThat = UUID()
        // `normal` launched a delegate but is not one itself.
        let owners: [UUID: UUID?] = [delegateOfNormal: .some(normal), childOfThat: .some(delegateOfNormal)]
        XCTAssertEqual(DelegateLineage.depth(of: childOfThat, owners: owners), 2)
        var released = owners
        released.removeValue(forKey: delegateOfNormal)
        XCTAssertEqual(DelegateLineage.depth(of: childOfThat, owners: released), 1,
                       "releasing the middle delegate breaks the run of hops")
    }

    func testDelegateDepthSurvivesAnOwnershipCycle() {
        let a = UUID(), b = UUID()
        let owners: [UUID: UUID?] = [a: .some(b), b: .some(a)]
        XCTAssertEqual(DelegateLineage.depth(of: a, owners: owners), 2)
        XCTAssertEqual(DelegateLineage.depth(of: b, owners: owners), 2)
        XCTAssertEqual(Set(DelegateLineage.descendants(of: a, owners: owners)), [b])
    }

    func testDelegateDescendantsAreEveryDelegateBelowAPanel() {
        let root = UUID(), first = UUID(), sibling = UUID(), second = UUID(), unrelated = UUID()
        let owners: [UUID: UUID?] = [
            first: .some(root),
            sibling: .some(root),
            second: .some(first),
            unrelated: .some(UUID()),
        ]
        let descendants = DelegateLineage.descendants(of: root, owners: owners)
        XCTAssertEqual(Set(descendants), [first, sibling, second])
        XCTAssertEqual(descendants.last, second, "nearest hops first")
        XCTAssertEqual(DelegateLineage.descendants(of: second, owners: owners), [])
    }

    func testAttentionIndexDerivesDepthFromPublishedDelegations() {
        let index = PanelAttentionIndex()
        let workspace = UUID(), otherWorkspace = UUID()
        let owner = UUID(), first = UUID(), second = UUID()
        func delegated(_ surface: UUID, by owner: UUID, in workspace: UUID, flag: String? = nil) -> PanelAttentionSnapshot {
            PanelAttentionSnapshot(
                workspaceId: workspace, surfaceId: surface, flagReason: flag,
                flagRaisedAt: flag == nil ? nil : Date(), delegated: true, delegatedBy: owner
            )
        }
        index.publish(delegated(second, by: first, in: otherWorkspace))
        XCTAssertEqual(index.delegationDepth(of: second), 1, "its owner is not known to be a delegate yet")
        index.publish(delegated(first, by: owner, in: workspace))
        XCTAssertEqual(index.delegationDepth(of: second), 2, "lineage crosses workspaces")
        XCTAssertEqual(index.delegationDepth(of: owner), 0)
        XCTAssertEqual(index.delegateDescendants(of: first), [second])

        index.publish(delegated(first, by: owner, in: workspace, flag: "needs a call"))
        XCTAssertEqual(index.delegationDepth(of: second), 2, "a flag does not change lineage")

        index.publish(PanelAttentionSnapshot(
            workspaceId: workspace, surfaceId: first, flagReason: nil, flagRaisedAt: nil, delegated: false
        ))
        XCTAssertEqual(index.delegationDepth(of: first), 0)
        XCTAssertEqual(index.delegationDepth(of: second), 1, "undelegating the middle panel shortens the lineage")

        index.publish(delegated(first, by: owner, in: workspace))
        index.remove(workspaceId: workspace, surfaceId: first)
        XCTAssertEqual(index.delegationDepth(of: second), 1)

        index.publish(delegated(first, by: owner, in: workspace))
        index.prune(workspaceId: workspace, validSurfaceIds: [])
        XCTAssertEqual(index.delegationDepth(of: second), 1, "pruning a workspace drops its delegates from the lineage")
        XCTAssertEqual(index.delegationDepth(of: first), 0)
    }

    func testDelegationLabelStatesTheTrueDepthOnlyBeyondTwoLines() {
        XCTAssertEqual(Workspace.delegationLabel(ownerTitle: nil, depth: 1), "Delegate")
        XCTAssertEqual(Workspace.delegationLabel(ownerTitle: "Lead", depth: 2), "Delegate of Lead")
        XCTAssertEqual(Workspace.delegationLabel(ownerTitle: "Lead", depth: 3), "Delegate of Lead, depth 3")
        XCTAssertEqual(Workspace.delegationLabel(ownerTitle: nil, depth: 4), "Delegate, depth 4")
    }

    func testLineageGeometryUsesWholePointsAndCapsAtTwoLines() {
        XCTAssertEqual(BonsplitActivityMarkLineage.displayedDepth(0), 0)
        XCTAssertEqual(BonsplitActivityMarkLineage.displayedDepth(1), 1)
        XCTAssertEqual(BonsplitActivityMarkLineage.displayedDepth(2), 2)
        XCTAssertEqual(BonsplitActivityMarkLineage.displayedDepth(7), 2)
        XCTAssertEqual(BonsplitActivityMarkLineage.markHeight(depth: 0), 9)
        XCTAssertEqual(BonsplitActivityMarkLineage.markHeight(depth: 1), 6)
        XCTAssertEqual(BonsplitActivityMarkLineage.markHeight(depth: 2), 4)
        XCTAssertEqual(BonsplitActivityMarkLineage.markHeight(depth: 5), 4)
        XCTAssertEqual(BonsplitActivityMarkLineage.ruleOffsets(depth: 0), [])
        XCTAssertEqual(BonsplitActivityMarkLineage.ruleOffsets(depth: 1), [8])
        XCTAssertEqual(BonsplitActivityMarkLineage.ruleOffsets(depth: 2), [5, 8])
        XCTAssertEqual(BonsplitActivityMarkLineage.ruleOffsets(depth: 9), [5, 8])
        XCTAssertEqual(BonsplitActivityMarkLineage.workingDotRows(depth: 1), 2, "3x2 dot grid")
        XCTAssertEqual(BonsplitActivityMarkLineage.workingDotRows(depth: 2), 1, "one row of three")
        for depth in 0...3 {
            let height = BonsplitActivityMarkLineage.markHeight(depth: depth)
            XCTAssertEqual(height, height.rounded())
            for y in BonsplitActivityMarkLineage.ruleOffsets(depth: depth) {
                XCTAssertEqual(y, y.rounded(), "no half-point lines")
                XCTAssertGreaterThanOrEqual(y, height + 1, "a point of air between the mark and its rules")
                XCTAssertLessThanOrEqual(y + BonsplitActivityMarkLineage.ruleThickness, 9)
            }
        }
    }

    func testPresentationWithoutLineageDepthStillDecodes() throws {
        let legacy = Data(#"{"alternatesWithBaseColor":false,"suppressesDefaultMotion":true}"#.utf8)
        let decoded = try JSONDecoder().decode(BonsplitTabActivityPresentation.self, from: legacy)
        XCTAssertNil(decoded.lineageDepth)
        let roundTrip = try JSONDecoder().decode(
            BonsplitTabActivityPresentation.self,
            from: JSONEncoder().encode(BonsplitTabActivityPresentation(lineageDepth: 3))
        )
        XCTAssertEqual(roundTrip.lineageDepth, 3)
    }

    func testDelegateIndexTracksOwnerAdoptionTransferAndRemoval() {
        let index = PanelAttentionIndex()
        let workspace = UUID()
        let surface = UUID()
        let firstOwner = UUID()
        let nextOwner = UUID()
        let first = PanelAttentionSnapshot(
            workspaceId: workspace,
            surfaceId: surface,
            flagReason: nil,
            flagRaisedAt: nil,
            delegated: true,
            delegatedBy: firstOwner
        )
        index.publish(first)
        XCTAssertEqual(index.delegatesOwned(by: firstOwner), [first])

        let transferred = PanelAttentionSnapshot(
            workspaceId: workspace,
            surfaceId: surface,
            flagReason: nil,
            flagRaisedAt: nil,
            delegated: true,
            delegatedBy: nextOwner
        )
        index.publish(transferred)
        XCTAssertTrue(index.delegatesOwned(by: firstOwner).isEmpty)
        XCTAssertEqual(index.delegatesOwned(by: nextOwner), [transferred])

        index.remove(workspaceId: workspace, surfaceId: surface)
        XCTAssertTrue(index.delegatesOwned(by: nextOwner).isEmpty)
    }

    func testDelegateReleasePlannerHandlesOwnerCloseAndMissingOwnerRestore() {
        let workspace = UUID()
        let owner = UUID()
        let liveDelegate = UUID()
        let simultaneouslyClosing = UUID()
        let legacySuppressed = UUID()
        let attention = [
            PanelAttentionSnapshot(
                workspaceId: workspace,
                surfaceId: liveDelegate,
                flagReason: nil,
                flagRaisedAt: nil,
                delegated: true,
                delegatedBy: owner
            ),
            PanelAttentionSnapshot(
                workspaceId: workspace,
                surfaceId: simultaneouslyClosing,
                flagReason: nil,
                flagRaisedAt: nil,
                delegated: true,
                delegatedBy: owner
            ),
            PanelAttentionSnapshot(
                workspaceId: workspace,
                surfaceId: legacySuppressed,
                flagReason: nil,
                flagRaisedAt: nil,
                delegated: true
            ),
        ]

        let closed = PanelAttentionReleasePlanner.forClosingPanels(
            [owner, simultaneouslyClosing],
            attention: attention
        )
        XCTAssertEqual(Set(closed.map(\.surfaceId)), Set([liveDelegate]))

        let restored = PanelAttentionReleasePlanner.forMissingOwners(
            livePanelIds: [liveDelegate, simultaneouslyClosing, legacySuppressed],
            attention: attention
        )
        XCTAssertEqual(
            Set(restored.map(\.surfaceId)),
            Set([liveDelegate, simultaneouslyClosing])
        )
    }

    func testAttentionMutationRejectsPayloadOverCapWithoutPartialCommitOrRevision() throws {
        let workspace = UUID()
        let surface = UUID()
        defer { store.removeSurface(workspaceId: workspace, surfaceId: surface) }
        let reason = "Needs review"

        var paddingCount = PanelMetadataStore.payloadCapBytes
        var base: [String: Any] = [:]
        while paddingCount > 0 {
            let candidate: [String: Any] = [
                "padding": String(repeating: "x", count: paddingCount),
            ]
            let withFlag = candidate.merging([MetadataKey.flag: reason]) { _, new in new }
            let baseSize = try JSONSerialization.data(withJSONObject: candidate).count
            let flaggedSize = try JSONSerialization.data(withJSONObject: withFlag).count
            if baseSize <= PanelMetadataStore.payloadCapBytes,
               flaggedSize > PanelMetadataStore.payloadCapBytes {
                base = candidate
                break
            }
            paddingCount -= 1
        }
        XCTAssertFalse(base.isEmpty, "test fixture must straddle the encoded payload cap")
        _ = try store.setMetadata(
            workspaceId: workspace,
            surfaceId: surface,
            partial: base,
            mode: .merge,
            source: .explicit
        )
        let before = store.getMetadata(workspaceId: workspace, surfaceId: surface)
        let beforeRevision = store.currentRevision()
        let beforeMetadata = try JSONSerialization.data(
            withJSONObject: before.metadata,
            options: [.sortedKeys]
        )
        let beforeSources = try JSONSerialization.data(
            withJSONObject: before.sources,
            options: [.sortedKeys]
        )

        XCTAssertThrowsError(
            try store.mutateAttention(
                workspaceId: workspace,
                surfaceId: surface,
                flag: .raise(reason, kind: nil)
            )
        ) {
            XCTAssertEqual(($0 as? PanelMetadataStore.WriteError)?.code, "payload_too_large")
        }

        let after = store.getMetadata(workspaceId: workspace, surfaceId: surface)
        XCTAssertEqual(
            try JSONSerialization.data(withJSONObject: after.metadata, options: [.sortedKeys]),
            beforeMetadata
        )
        XCTAssertEqual(
            try JSONSerialization.data(withJSONObject: after.sources, options: [.sortedKeys]),
            beforeSources
        )
        XCTAssertEqual(store.currentRevision(), beforeRevision)
        XCTAssertNil(store.attentionSnapshot(workspaceId: workspace, surfaceId: surface).flagReason)
        XCTAssertNil(store.getSource(workspaceId: workspace, surfaceId: surface, key: MetadataKey.flag))
    }

    func testSnapshotRestorePreservesAttentionReasonSuppressionAndRaiseTimestamp() {
        let workspace = UUID()
        let surface = UUID()
        defer { store.removeSurface(workspaceId: workspace, surfaceId: surface) }
        let raisedAt: Double = 1_725_000_123
        let caller = UUID()
        let ownerPanelId = UUID()

        store.restoreFromSnapshot(
            workspaceId: workspace,
            surfaceId: surface,
            values: [
                MetadataKey.flag: "Need a deployment decision",
                MetadataKey.legacyFlagCallerSurfaceId: caller.uuidString,
                MetadataKey.suppressed: true,
                MetadataKey.delegatedBy: ownerPanelId.uuidString,
            ],
            sources: [
                MetadataKey.flag: .init(source: .explicit, ts: raisedAt),
                MetadataKey.legacyFlagCallerSurfaceId: .init(
                    source: .heuristic,
                    ts: raisedAt + 99
                ),
                MetadataKey.suppressed: .init(source: .explicit, ts: raisedAt + 1),
                MetadataKey.delegatedBy: .init(source: .explicit, ts: raisedAt + 1),
            ]
        )
        let snapshot = store.attentionSnapshot(workspaceId: workspace, surfaceId: surface)
        XCTAssertEqual(snapshot.flagReason, "Need a deployment decision")
        XCTAssertEqual(snapshot.flagCallerPanelId, caller)
        XCTAssertTrue(snapshot.suppressed)
        XCTAssertEqual(snapshot.delegatedBy, ownerPanelId)
        XCTAssertEqual(snapshot.flagRaisedAt?.timeIntervalSince1970, raisedAt)
        XCTAssertEqual(
            store.getSource(workspaceId: workspace, surfaceId: surface, key: MetadataKey.flag),
            .explicit
        )
        XCTAssertEqual(
            store.getSource(
                workspaceId: workspace,
                surfaceId: surface,
                key: MetadataKey.legacyFlagCallerSurfaceId
            ),
            .explicit
        )
        XCTAssertEqual(
            store.getSource(workspaceId: workspace, surfaceId: surface, key: MetadataKey.suppressed),
            .explicit
        )
    }

    func testSnapshotRestoreCanonicalizesAttentionSourcesAndRejectsAdversarialValues() {
        let workspace = UUID()
        let validSurface = UUID()
        let invalidSurface = UUID()
        defer {
            store.removeSurface(workspaceId: workspace, surfaceId: validSurface)
            store.removeSurface(workspaceId: workspace, surfaceId: invalidSurface)
        }
        let epoch: Double = 1_725_000_999

        store.restoreFromSnapshot(
            workspaceId: workspace,
            surfaceId: validSurface,
            values: [
                MetadataKey.flag: "Need operator approval",
                MetadataKey.suppressed: true,
                "opaque": "preserved",
            ],
            sources: [
                MetadataKey.flag: .init(source: .heuristic, ts: epoch),
                MetadataKey.suppressed: .init(source: .osc, ts: .infinity),
                "opaque": .init(source: .declare, ts: 12),
            ]
        )
        let valid = store.attentionSnapshot(workspaceId: workspace, surfaceId: validSurface)
        XCTAssertEqual(valid.flagReason, "Need operator approval")
        XCTAssertEqual(valid.flagRaisedAt?.timeIntervalSince1970, epoch)
        XCTAssertTrue(valid.suppressed)
        XCTAssertTrue(valid.delegated)
        XCTAssertNil(valid.delegatedBy, "legacy suppressed state has no owner to auto-release")
        XCTAssertEqual(
            store.getSource(workspaceId: workspace, surfaceId: validSurface, key: MetadataKey.flag),
            .explicit
        )
        XCTAssertEqual(
            store.getSource(workspaceId: workspace, surfaceId: validSurface, key: MetadataKey.suppressed),
            .explicit
        )
        XCTAssertEqual(
            store.getMetadata(workspaceId: workspace, surfaceId: validSurface)
                .metadata["opaque"] as? String,
            "preserved"
        )

        store.restoreFromSnapshot(
            workspaceId: workspace,
            surfaceId: invalidSurface,
            values: [
                MetadataKey.flag: " two lines\n",
                MetadataKey.suppressed: "true",
            ],
            sources: [
                MetadataKey.flag: .init(source: .explicit, ts: .nan),
                MetadataKey.suppressed: .init(source: .explicit, ts: -1),
            ]
        )
        let invalid = store.attentionSnapshot(workspaceId: workspace, surfaceId: invalidSurface)
        XCTAssertNil(invalid.flagReason)
        XCTAssertNil(invalid.flagRaisedAt)
        XCTAssertFalse(invalid.suppressed)
        XCTAssertNil(
            store.getSource(workspaceId: workspace, surfaceId: invalidSurface, key: MetadataKey.flag)
        )
        XCTAssertNil(
            store.getSource(
                workspaceId: workspace,
                surfaceId: invalidSurface,
                key: MetadataKey.suppressed
            )
        )
    }

    func testFlagOverridesSuppressionWithoutChangingRawLifecycle() {
        XCTAssertEqual(
            PanelAttentionSnapshot.presentedState(.waiting, flagged: false, suppressed: true),
            .idle
        )
        XCTAssertEqual(
            PanelAttentionSnapshot.presentedState(.waiting, flagged: true, suppressed: true),
            .waiting
        )
        XCTAssertEqual(
            PanelAttentionSnapshot.presentedState(.working, flagged: false, suppressed: true),
            .working
        )
    }

    func testEveryLifecycleFlagSuppressionCombination() {
        for state in WorkspacePulseState.allCases {
            for flagged in [false, true] {
                for suppressed in [false, true] {
                    let expected: WorkspacePulseState =
                        state == .waiting && suppressed && !flagged ? .idle : state
                    XCTAssertEqual(
                        PanelAttentionSnapshot.presentedState(
                            state,
                            flagged: flagged,
                            suppressed: suppressed
                        ),
                        expected,
                        "\(state) flagged=\(flagged) suppressed=\(suppressed)"
                    )
                }
            }
        }
    }

    func testPanelResolverUsesSuppressionOnlyForExactUnreadDemand() {
        XCTAssertEqual(
            PanelActivityResolver.resolve(
                hasExactSurfaceNotification: true,
                derivedActivity: .working,
                terminalType: "codex",
                flagged: false,
                suppressed: true
            ),
            .idle
        )
        XCTAssertEqual(
            PanelActivityResolver.resolve(
                hasExactSurfaceNotification: true,
                derivedActivity: .idle,
                terminalType: "codex",
                flagged: true,
                suppressed: true
            ),
            .waiting
        )
        XCTAssertEqual(
            PanelActivityResolver.resolve(
                hasExactSurfaceNotification: false,
                derivedActivity: .working,
                terminalType: "codex",
                flagged: false,
                suppressed: true
            ),
            .running
        )
    }

    func testOldestFlagOrderingUsesStableTieBreaks() {
        let workspaceA = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let workspaceB = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let surfaceA = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let surfaceB = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!
        let older = PanelAttentionSnapshot(
            workspaceId: workspaceB,
            surfaceId: surfaceB,
            flagReason: "older",
            flagRaisedAt: Date(timeIntervalSince1970: 10),
            suppressed: true
        )
        let tiedA = PanelAttentionSnapshot(
            workspaceId: workspaceA,
            surfaceId: surfaceA,
            flagReason: "tie A",
            flagRaisedAt: Date(timeIntervalSince1970: 20),
            suppressed: false
        )
        let tiedB = PanelAttentionSnapshot(
            workspaceId: workspaceB,
            surfaceId: surfaceA,
            flagReason: "tie B",
            flagRaisedAt: Date(timeIntervalSince1970: 20),
            suppressed: false
        )
        XCTAssertEqual(
            AttentionJumpSelector.orderedFlags([tiedB, older, tiedA]).map(\.flagReason),
            ["older", "tie A", "tie B"]
        )
    }

    func testFailClosedCommitGateCancelsPendingMutationAfterTimeout() {
        let mutationCount = AttentionTestBox(0)
        let scheduled = AttentionTestBox<(@Sendable () -> Void)?>(nil)
        let gate = FailClosedCommitGate<Int> {
            mutationCount.set(mutationCount.get() + 1)
            return 7
        }
        gate.enqueue { work in
            scheduled.set(work)
        }

        XCTAssertNil(gate.wait(timeout: 0.001))
        scheduled.get()?()
        XCTAssertEqual(mutationCount.get(), 0, "Timed-out pending work must be a permanent no-op")
    }

    func testFailClosedCommitGateWaitsThroughRunningCommitBeforeResponse() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let order = AttentionTestBox<[String]>([])
        let gate = FailClosedCommitGate<Int> {
            order.set(order.get() + ["commit.started"])
            started.signal()
            release.wait()
            order.set(order.get() + ["commit.finished"])
            return 9
        }
        gate.enqueue { work in
            DispatchQueue.global(qos: .userInitiated).async(execute: work)
        }
        XCTAssertEqual(started.wait(timeout: .now() + 1), .success)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.02) {
            release.signal()
        }

        XCTAssertEqual(gate.wait(timeout: 0.001), 9)
        order.set(order.get() + ["response"])
        XCTAssertEqual(order.get(), ["commit.started", "commit.finished", "response"])
    }

    func testFlagListSocketMethodReturnsOldestFirstWithCanonicalFields() {
        let workspace = UUID()
        let olderSurface = UUID()
        let newerSurface = UUID()
        let olderCaller = UUID()
        let controller = TerminalController.shared
        let namedKind = PanelFlagKind(id: "chief-of-staff", name: "Chief of Staff", color: .green, emoji: "🧭")
        PanelAttentionIndex.shared.publish(
            PanelAttentionSnapshot(
                workspaceId: workspace,
                surfaceId: newerSurface,
                flagReason: "newer",
                flagKind: namedKind,
                flagRaisedAt: Date(timeIntervalSince1970: 20),
                suppressed: false
            )
        )
        PanelAttentionIndex.shared.publish(
            PanelAttentionSnapshot(
                workspaceId: workspace,
                surfaceId: olderSurface,
                flagReason: "older",
                flagRaisedAt: Date(timeIntervalSince1970: 10),
                flagCallerPanelId: olderCaller,
                suppressed: true
            )
        )
        defer {
            PanelAttentionIndex.shared.remove(workspaceId: workspace, surfaceId: olderSurface)
            PanelAttentionIndex.shared.remove(workspaceId: workspace, surfaceId: newerSurface)
        }

        let response = AttentionTestBox<String?>(nil)
        let completed = expectation(description: "flag.list worker response")
        DispatchQueue.global(qos: .userInitiated).async {
            response.set(
                controller.socketWorkerV2Response(
                    TerminalController.V2SocketRequest(id: 17, method: "flag.list", params: [:])
                )
            )
            completed.fulfill()
        }
        wait(for: [completed], timeout: 10)

        let data = try! XCTUnwrap(response.get()?.data(using: .utf8))
        let object = try! XCTUnwrap(
            try! JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(object["ok"] as? Bool, true)
        let result = try! XCTUnwrap(object["result"] as? [String: Any])
        let flags = try! XCTUnwrap(result["flags"] as? [[String: Any]])
        XCTAssertEqual(result["count"] as? Int, 2)
        XCTAssertEqual(flags.compactMap { $0["reason"] as? String }, ["older", "newer"])
        XCTAssertEqual(flags.first?["suppressed"] as? Bool, true)
        XCTAssertEqual(flags.first?["workspace_id"] as? String, workspace.uuidString)
        XCTAssertEqual(flags.first?["panel_id"] as? String, olderSurface.uuidString)
        XCTAssertNil(flags.first?["tab_id"], "C11-345: tab_* keys are no longer emitted")
        XCTAssertNil(flags.first?["surface_id"], "C11-337: surface_* keys are no longer emitted")
        XCTAssertTrue(flags.first?["kind"] is NSNull, "generic flags keep an explicit null snapshot")
        let newerSnapshot = try! XCTUnwrap(flags.last?["kind"] as? [String: Any])
        XCTAssertEqual(newerSnapshot["id"] as? String, "chief-of-staff")
        XCTAssertEqual(newerSnapshot["color"] as? String, "green")
        XCTAssertEqual(
            flags.first?["caller_panel_id"] as? String,
            olderCaller.uuidString
        )
    }

    func testAgentFlagRaiseRequiresCallerSurfaceBeforeMainThreadCommit() {
        let controller = TerminalController.shared
        let response = AttentionTestBox<String?>(nil)
        let completed = expectation(description: "flag.raise validation response")
        DispatchQueue.global(qos: .userInitiated).async {
            response.set(
                controller.socketWorkerV2Response(
                    TerminalController.V2SocketRequest(
                        id: 18,
                        method: "flag.raise",
                        params: [
                            "surface_id": UUID().uuidString,
                            "reason": "Needs operator",
                            "by": "agent",
                        ]
                    )
                )
            )
            completed.fulfill()
        }
        wait(for: [completed], timeout: 10)

        let data = try! XCTUnwrap(response.get()?.data(using: .utf8))
        let object = try! XCTUnwrap(
            try! JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(object["ok"] as? Bool, false)
        let error = try! XCTUnwrap(object["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "missing_caller_surface")
    }

    func testFlagRaiseRejectsUnknownKindBeforeCallerValidationOrCommit() {
        let controller = TerminalController.shared
        let response = AttentionTestBox<String?>(nil)
        let completed = expectation(description: "unknown flag kind rejected before commit")
        DispatchQueue.global(qos: .userInitiated).async {
            response.set(
                controller.socketWorkerV2Response(
                    TerminalController.V2SocketRequest(
                        id: 181,
                        method: "flag.raise",
                        params: [
                            "surface_id": UUID().uuidString,
                            "reason": "Needs operator",
                            "kind": "not-registered",
                            "by": "agent",
                        ]
                    )
                )
            )
            completed.fulfill()
        }
        wait(for: [completed], timeout: 10)

        let data = try! XCTUnwrap(response.get()?.data(using: .utf8))
        let object = try! XCTUnwrap(try! JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["ok"] as? Bool, false)
        let error = try! XCTUnwrap(object["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "invalid_params")
        XCTAssertEqual(error["message"] as? String, "kind must be the id of a registered flag kind")
    }

    func testFlagKindSocketMethodsListValidateSaveAndRemove() throws {
        let controller = TerminalController.shared
        let registry = PanelFlagKindRegistry.shared
        let id = "socket-test-\(UUID().uuidString.lowercased())"
        defer { _ = try? registry.remove(id: id) }

        func send(_ method: String, params: [String: Any], requestID: Int) throws -> [String: Any] {
            let response = AttentionTestBox<String?>(nil)
            let completed = expectation(description: "\(method) response")
            DispatchQueue.global(qos: .userInitiated).async {
                response.set(controller.socketWorkerV2Response(
                    TerminalController.V2SocketRequest(id: requestID, method: method, params: params)
                ))
                completed.fulfill()
            }
            wait(for: [completed], timeout: 10)
            let data = try XCTUnwrap(response.get()?.data(using: .utf8))
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        let listed = try send("flag.kind.list", params: [:], requestID: 182)
        XCTAssertEqual(listed["ok"] as? Bool, true)
        let kinds = try XCTUnwrap((listed["result"] as? [String: Any])?["kinds"] as? [[String: Any]])
        XCTAssertTrue(kinds.contains { $0["id"] as? String == "chief-of-staff" })
        XCTAssertTrue(kinds.contains { $0["id"] as? String == "merge-issue" })
        // C11H-226: every listed kind says when it was last raised (null if never) and how often.
        XCTAssertTrue(kinds.allSatisfy { $0.keys.contains("last_raised_at") && $0["raise_count"] is Int })

        let invalid = try send("flag.kind.set", params: [
            "id": id, "name": "Socket Test", "color": "blue",
        ], requestID: 183)
        XCTAssertEqual(invalid["ok"] as? Bool, false)
        XCTAssertEqual((invalid["error"] as? [String: Any])?["code"] as? String, "invalid_params")
        XCTAssertNil(registry.kind(id: id))

        let kind = PanelFlagKind(id: id, name: "Socket Test", color: .pink, emoji: "🧪")
        let saved = try send("flag.kind.set", params: [
            "id": id, "name": kind.name, "color": kind.color.rawValue, "emoji": kind.emoji!,
        ], requestID: 184)
        XCTAssertEqual(saved["ok"] as? Bool, true)
        XCTAssertEqual(registry.kind(id: id), kind)

        let removed = try send("flag.kind.rm", params: ["id": id], requestID: 185)
        XCTAssertEqual(removed["ok"] as? Bool, true)
        XCTAssertEqual((removed["result"] as? [String: Any])?["removed"] as? Bool, true)
        XCTAssertNil(registry.kind(id: id))
    }

    func testAgentDelegationRequiresCallerSurfaceBeforeMainThreadCommit() {
        let controller = TerminalController.shared
        let response = AttentionTestBox<String?>(nil)
        let completed = expectation(description: "flag.delegate validation response")
        DispatchQueue.global(qos: .userInitiated).async {
            response.set(
                controller.socketWorkerV2Response(
                    TerminalController.V2SocketRequest(
                        id: 19,
                        method: "flag.delegate",
                        params: [
                            "surface_id": UUID().uuidString,
                            "by": "agent",
                        ]
                    )
                )
            )
            completed.fulfill()
        }
        wait(for: [completed], timeout: 10)

        let data = try! XCTUnwrap(response.get()?.data(using: .utf8))
        let object = try! XCTUnwrap(
            try! JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(object["ok"] as? Bool, false)
        let error = try! XCTUnwrap(object["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "missing_caller_surface")
    }

    func testSocketRejectsInternalC11ActorForDelegation() {
        let controller = TerminalController.shared
        let response = AttentionTestBox<String?>(nil)
        let completed = expectation(description: "internal actor validation response")
        DispatchQueue.global(qos: .userInitiated).async {
            response.set(
                controller.socketWorkerV2Response(
                    TerminalController.V2SocketRequest(
                        id: 20,
                        method: "flag.delegate",
                        params: [
                            "surface_id": UUID().uuidString,
                            "caller_panel_id": UUID().uuidString,
                            "by": "c11",
                        ]
                    )
                )
            )
            completed.fulfill()
        }
        wait(for: [completed], timeout: 10)

        let data = try! XCTUnwrap(response.get()?.data(using: .utf8))
        let object = try! XCTUnwrap(
            try! JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(object["ok"] as? Bool, false)
        let error = try! XCTUnwrap(object["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "invalid_params")
    }

    func testLaunchSequencerStampsIdentityAndAttentionBeforeSendingCommand() {
        var order: [String] = []
        AgentLaunchAttentionSequencer.stampThenSend(
            stampIdentity: { order.append("identity") },
            stampDelegation: { order.append("delegation") },
            stampFlag: { order.append("flag") },
            sendCommand: { order.append("command") }
        )
        XCTAssertEqual(order, ["identity", "delegation", "flag", "command"])
    }

    func testNotificationIndexesRetainSuppressedHistoryButExcludeItsSignal() {
        let workspace = UUID()
        let suppressedSurface = UUID()
        let visibleSurface = UUID()
        let suppressed = notification(workspace: workspace, surface: suppressedSurface)
        let visible = notification(workspace: workspace, surface: visibleSurface)

        let indexes = TerminalNotificationStore.buildIndexes(
            for: [visible, suppressed],
            signalEligible: { $0.surfaceId != suppressedSurface }
        )
        XCTAssertEqual(indexes.rawUnreadCount, 2)
        XCTAssertEqual(indexes.unreadCount, 1)
        XCTAssertTrue(
            indexes.rawUnreadByWorkspaceSurface.contains(
                .init(workspaceId: workspace, surfaceId: suppressedSurface)
            )
        )
        XCTAssertFalse(
            indexes.unreadByWorkspaceSurface.contains(
                .init(workspaceId: workspace, surfaceId: suppressedSurface)
            )
        )
    }

    func testLowerIfFlaggedNoopsWhenUnflaggedAndLowersRaisedFlag() throws {
        let workspace = UUID()
        let surface = UUID()
        let notificationStore = TerminalNotificationStore.shared
        notificationStore.configureDirectFlagAuthorizationHandlerForTesting { completion in
            completion(true)
        }
        notificationStore.configureDirectFlagAddHandlerForTesting { _, _ in }
        defer {
            notificationStore.resetDirectFlagDeliveryHandlersForTesting()
            PanelAttentionService.shared.remove(workspaceId: workspace, surfaceId: surface)
        }

        XCTAssertNil(
            try PanelAttentionService.shared.lowerIfFlagged(
                workspaceId: workspace,
                surfaceId: surface,
                by: .operator
            ),
            "lowerIfFlagged must be a no-op when nothing is raised (typing hot path)"
        )

        _ = try PanelAttentionService.shared.raise(
            workspaceId: workspace,
            surfaceId: surface,
            reason: "Need operator input",
            title: nil
        )
        XCTAssertTrue(
            PanelAttentionIndex.shared.snapshot(workspaceId: workspace, surfaceId: surface).isFlagged
        )

        XCTAssertNotNil(
            try PanelAttentionService.shared.lowerIfFlagged(
                workspaceId: workspace,
                surfaceId: surface,
                by: .operator
            )
        )
        XCTAssertFalse(
            PanelAttentionIndex.shared.snapshot(workspaceId: workspace, surfaceId: surface).isFlagged
        )
    }

    func testSuppressionEdgesRetainRawHistoryWhileTogglingSignalDemand() throws {
        let workspace = UUID()
        let surface = UUID()
        let notificationStore = TerminalNotificationStore.shared
        let originalNotifications = notificationStore.notifications
        var edges: [Bool] = []
        notificationStore.replaceNotificationsForTesting([])
        notificationStore.configureWaitingEdgeHandlerForTesting { entered, workspaceId in
            if workspaceId == workspace { edges.append(entered) }
        }
        defer {
            notificationStore.resetWaitingEdgeHandlerForTesting()
            notificationStore.replaceNotificationsForTesting(originalNotifications)
            PanelAttentionService.shared.remove(workspaceId: workspace, surfaceId: surface)
        }

        notificationStore.replaceNotificationsForTesting([
            notification(workspace: workspace, surface: surface)
        ])
        _ = try PanelAttentionService.shared.suppress(
            workspaceId: workspace,
            surfaceId: surface,
            by: .operator
        )
        XCTAssertEqual(notificationStore.rawUnreadCount, 1)
        XCTAssertEqual(notificationStore.unreadCount, 0)
        _ = try PanelAttentionService.shared.unsuppress(
            workspaceId: workspace,
            surfaceId: surface,
            by: .operator
        )
        XCTAssertEqual(notificationStore.rawUnreadCount, 1)
        XCTAssertEqual(notificationStore.unreadCount, 1)
        XCTAssertEqual(edges, [true, false, true])
    }

    func testRemoveAndPruneClearHistoryBeforeDroppingSuppressionProjection() {
        let workspace = UUID()
        let removedSurface = UUID()
        let prunedSurface = UUID()
        let notificationStore = TerminalNotificationStore.shared
        let originalNotifications = notificationStore.notifications
        var edges: [Bool] = []
        notificationStore.replaceNotificationsForTesting([])
        notificationStore.configureWaitingEdgeHandlerForTesting { entered, workspaceId in
            if workspaceId == workspace { edges.append(entered) }
        }
        defer {
            notificationStore.resetWaitingEdgeHandlerForTesting()
            notificationStore.replaceNotificationsForTesting(originalNotifications)
            PanelAttentionService.shared.remove(workspaceId: workspace, surfaceId: removedSurface)
            PanelAttentionService.shared.remove(workspaceId: workspace, surfaceId: prunedSurface)
        }

        PanelAttentionService.shared.restore(
            PanelAttentionSnapshot(
                workspaceId: workspace,
                surfaceId: removedSurface,
                flagReason: nil,
                flagRaisedAt: nil,
                suppressed: true
            )
        )
        notificationStore.replaceNotificationsForTesting([
            notification(workspace: workspace, surface: removedSurface)
        ])
        XCTAssertEqual(notificationStore.rawUnreadCount, 1)
        XCTAssertEqual(notificationStore.unreadCount, 0)
        edges.removeAll()

        PanelAttentionService.shared.remove(workspaceId: workspace, surfaceId: removedSurface)
        XCTAssertEqual(notificationStore.rawUnreadCount, 0)
        XCTAssertEqual(notificationStore.unreadCount, 0)
        XCTAssertTrue(edges.isEmpty, "Close must not manufacture waiting.entered/left edges")
        XCTAssertFalse(
            PanelAttentionIndex.shared.snapshot(
                workspaceId: workspace,
                surfaceId: removedSurface
            ).suppressed
        )

        PanelAttentionService.shared.restore(
            PanelAttentionSnapshot(
                workspaceId: workspace,
                surfaceId: prunedSurface,
                flagReason: nil,
                flagRaisedAt: nil,
                suppressed: true
            )
        )
        notificationStore.replaceNotificationsForTesting([
            notification(workspace: workspace, surface: prunedSurface)
        ])
        edges.removeAll()
        PanelAttentionService.shared.prune(workspaceId: workspace, validSurfaceIds: [])
        XCTAssertEqual(notificationStore.rawUnreadCount, 0)
        XCTAssertTrue(edges.isEmpty, "Prune must not expose invalid-surface demand transiently")
        XCTAssertFalse(
            PanelAttentionIndex.shared.snapshot(
                workspaceId: workspace,
                surfaceId: prunedSurface
            ).suppressed
        )
    }

    func testGenericMetadataMutationCannotBypassAttentionService() throws {
        let workspace = UUID()
        let surface = UUID()
        defer { store.removeSurface(workspaceId: workspace, surfaceId: surface) }

        XCTAssertThrowsError(
            try store.setMetadata(
                workspaceId: workspace,
                surfaceId: surface,
                partial: [
                    MetadataKey.flag: "Bypass",
                    MetadataKey.legacyFlagCallerSurfaceId: UUID().uuidString,
                ],
                mode: .merge,
                source: .explicit
            )
        ) {
            XCTAssertEqual(($0 as? PanelMetadataStore.WriteError)?.code, "attention_requires_service")
        }
        XCTAssertFalse(
            store.setInternal(
                workspaceId: workspace,
                surfaceId: surface,
                key: MetadataKey.suppressed,
                value: true,
                source: .explicit
            )
        )
        XCTAssertFalse(
            store.setInternal(
                workspaceId: workspace,
                surfaceId: surface,
                key: MetadataKey.legacyFlagCallerSurfaceId,
                value: UUID().uuidString,
                source: .explicit
            )
        )
        _ = try store.mutateAttention(
            workspaceId: workspace,
            surfaceId: surface,
            flag: .raise("Canonical", kind: nil)
        )
        XCTAssertThrowsError(
            try store.clearMetadata(
                workspaceId: workspace,
                surfaceId: surface,
                keys: nil,
                source: .explicit
            )
        ) {
            XCTAssertEqual(($0 as? PanelMetadataStore.WriteError)?.code, "attention_requires_service")
        }
    }

    func testDirectFlagDeliveryPiercesSuppressionWithoutCreatingHistoryRecord() throws {
        let workspace = UUID()
        let surface = UUID()
        let notificationStore = TerminalNotificationStore.shared
        let originalHistoryCount = notificationStore.notifications.count
        var delivered: [TerminalNotification] = []
        var replacementOrder: [String] = []
        notificationStore.configureFlagNotificationReplacementHandlerForTesting {
            identifier,
            add in
            replacementOrder.append("remove:\(identifier)")
            add()
        }
        notificationStore.configureDirectFlagAuthorizationHandlerForTesting { completion in
            completion(true)
        }
        notificationStore.configureDirectFlagAddHandlerForTesting { notification, _ in
            replacementOrder.append("add:\(notification.systemIdentifier ?? "")")
            delivered.append(notification)
        }
        defer {
            notificationStore.resetFlagNotificationReplacementHandlerForTesting()
            notificationStore.resetDirectFlagDeliveryHandlersForTesting()
            PanelAttentionService.shared.remove(workspaceId: workspace, surfaceId: surface)
        }

        _ = try PanelAttentionService.shared.suppress(
            workspaceId: workspace,
            surfaceId: surface,
            by: .operator
        )
        _ = try PanelAttentionService.shared.raise(
            workspaceId: workspace,
            surfaceId: surface,
            reason: "Blocked on operator decision",
            title: "Build agent"
        )
        _ = try PanelAttentionService.shared.raise(
            workspaceId: workspace,
            surfaceId: surface,
            reason: "Blocked on revised operator decision",
            title: "Build agent"
        )

        XCTAssertEqual(delivered.count, 2)
        XCTAssertEqual(delivered.last?.body, "Blocked on revised operator decision")
        XCTAssertEqual(delivered[0].systemIdentifier, delivered[1].systemIdentifier)
        XCTAssertEqual(
            replacementOrder,
            delivered.flatMap { notification in
                let identifier = notification.systemIdentifier ?? ""
                return ["remove:\(identifier)", "add:\(identifier)"]
            },
            "Each active-epoch revision must finish removal before scheduling its replacement"
        )
        XCTAssertEqual(notificationStore.notifications.count, originalHistoryCount)

        _ = try PanelAttentionService.shared.lower(
            workspaceId: workspace,
            surfaceId: surface,
            by: .operator
        )
        _ = try PanelAttentionService.shared.raise(
            workspaceId: workspace,
            surfaceId: surface,
            reason: "New active epoch",
            title: "Build agent"
        )
        XCTAssertEqual(delivered.count, 3)
        XCTAssertNotEqual(delivered[1].systemIdentifier, delivered[2].systemIdentifier)
    }

    func testLowerInvalidatesPendingDirectFlagAuthorizationBeforeExternalAdd() throws {
        let workspace = UUID()
        let surface = UUID()
        let notificationStore = TerminalNotificationStore.shared
        var authorizationCompletions: [(Bool) -> Void] = []
        var added: [TerminalNotification] = []
        var customCommands: [TerminalNotification] = []
        notificationStore.configureFlagNotificationReplacementHandlerForTesting { _, add in add() }
        notificationStore.configureDirectFlagAuthorizationHandlerForTesting { completion in
            authorizationCompletions.append(completion)
        }
        notificationStore.configureDirectFlagAddHandlerForTesting { notification, _ in
            added.append(notification)
        }
        notificationStore.configureDirectFlagCustomCommandHandlerForTesting {
            customCommands.append($0)
        }
        defer {
            notificationStore.resetFlagNotificationReplacementHandlerForTesting()
            notificationStore.resetDirectFlagDeliveryHandlersForTesting()
            PanelAttentionService.shared.remove(workspaceId: workspace, surfaceId: surface)
        }

        _ = try PanelAttentionService.shared.raise(
            workspaceId: workspace,
            surfaceId: surface,
            reason: "Waiting for operator",
            title: "Build agent"
        )
        XCTAssertEqual(authorizationCompletions.count, 1)
        _ = try PanelAttentionService.shared.lower(
            workspaceId: workspace,
            surfaceId: surface,
            by: .operator
        )

        authorizationCompletions[0](true)
        XCTAssertTrue(added.isEmpty, "lowered flag must not resume a stale direct add")
        XCTAssertTrue(customCommands.isEmpty)
    }

    func testReasonRevisionSupersedesStaleAuthorizationAndAddCompletion() throws {
        let workspace = UUID()
        let surface = UUID()
        let notificationStore = TerminalNotificationStore.shared
        var authorizationCompletions: [(Bool) -> Void] = []
        var added: [TerminalNotification] = []
        var addCompletions: [(Error?) -> Void] = []
        var customCommands: [TerminalNotification] = []
        let customCommandRan = expectation(description: "latest direct flag custom command")
        notificationStore.configureFlagNotificationReplacementHandlerForTesting { _, add in add() }
        notificationStore.configureDirectFlagAuthorizationHandlerForTesting { completion in
            authorizationCompletions.append(completion)
        }
        notificationStore.configureDirectFlagAddHandlerForTesting { notification, completion in
            added.append(notification)
            addCompletions.append(completion)
        }
        notificationStore.configureDirectFlagCustomCommandHandlerForTesting { notification in
            customCommands.append(notification)
            customCommandRan.fulfill()
        }
        defer {
            notificationStore.resetFlagNotificationReplacementHandlerForTesting()
            notificationStore.resetDirectFlagDeliveryHandlersForTesting()
            PanelAttentionService.shared.remove(workspaceId: workspace, surfaceId: surface)
        }

        _ = try PanelAttentionService.shared.raise(
            workspaceId: workspace,
            surfaceId: surface,
            reason: "First reason",
            title: "Build agent"
        )
        _ = try PanelAttentionService.shared.raise(
            workspaceId: workspace,
            surfaceId: surface,
            reason: "Second reason",
            title: "Build agent"
        )
        XCTAssertEqual(authorizationCompletions.count, 2)

        authorizationCompletions[0](true)
        XCTAssertTrue(added.isEmpty, "superseded authorization must not add stale content")
        authorizationCompletions[1](true)
        XCTAssertEqual(added.map(\.body), ["Second reason"])
        XCTAssertEqual(addCompletions.count, 1)

        _ = try PanelAttentionService.shared.raise(
            workspaceId: workspace,
            surfaceId: surface,
            reason: "Latest reason",
            title: "Build agent"
        )
        XCTAssertEqual(authorizationCompletions.count, 3)
        authorizationCompletions[2](true)
        XCTAssertEqual(added.map(\.body), ["Second reason", "Latest reason"])
        XCTAssertEqual(added[0].systemIdentifier, added[1].systemIdentifier)
        XCTAssertEqual(addCompletions.count, 2)

        addCompletions[0](nil)
        addCompletions[1](nil)
        wait(for: [customCommandRan], timeout: 10)
        XCTAssertEqual(customCommands.map(\.body), ["Latest reason"])
        XCTAssertEqual(added.last?.body, "Latest reason", "newest same-epoch delivery must survive")
    }

    private func notification(workspace: UUID, surface: UUID) -> TerminalNotification {
        TerminalNotification(
            id: UUID(),
            workspaceId: workspace,
            surfaceId: surface,
            title: "Waiting",
            subtitle: "",
            body: "",
            createdAt: Date(),
            isRead: false
        )
    }
}

/// The sidebar flag buttons' model (C11H-223, C11H-224): kinds are flat groups
/// in a fixed order, one button each.
final class FlagKindSummaryTests: XCTestCase {
    private let cos = PanelFlagKind(id: "chief-of-staff", name: "Chief of Staff", color: .green, emoji: nil)
    private let merge = PanelFlagKind(id: "merge-issue", name: "Merge Issue", color: .red, emoji: nil)

    private func flag(_ kind: PanelFlagKind?, at seconds: TimeInterval) -> PanelAttentionSnapshot {
        PanelAttentionSnapshot(workspaceId: UUID(), surfaceId: UUID(), flagReason: "r", flagKind: kind,
                               flagRaisedAt: Date(timeIntervalSince1970: seconds), delegated: false)
    }

    func testGroupsAreGenericFirstAndTheStackPutsTheGenericButtonLast() {
        let flags = [flag(nil, at: 5), flag(merge, at: 1), flag(cos, at: 3), flag(nil, at: 2), flag(merge, at: 4)]
        let summary = FlagKindSummary(orderedFlags: AttentionJumpSelector.orderedFlags(flags))
        XCTAssertEqual(summary.groups.map(\.id), ["", "chief-of-staff", "merge-issue"])
        XCTAssertEqual(summary.groups.map(\.count), [2, 1, 2])
        XCTAssertEqual(summary.total, 5)
        // Top to bottom: named kinds by id, then the purple generic button.
        XCTAssertEqual(summary.stackOrder.map(\.id), ["chief-of-staff", "merge-issue", ""])
        // Each button jumps to its own kind's oldest flag.
        XCTAssertEqual(summary.groups[0].oldest.panelID, flags[3].surfaceId)
        XCTAssertEqual(summary.groups[2].oldest.panelID, flags[1].surfaceId)
        XCTAssertEqual(FlagKindSummary(orderedFlags: []).stackOrder, [])
    }

    /// One entry this build can't read (a later build's color) skips only that
    /// kind, and a write here keeps it stored for the build that can read it.
    func testAnUnreadableRegistryEntrySkipsOnlyThatKind() throws {
        let suite = "c11.flagKinds.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stored: [[String: Any]] = [
            ["id": "studio", "name": "Studio", "color": "lime"],
            ["id": "future", "name": "Future", "color": "ultraviolet"],
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: stored), forKey: PanelFlagKindRegistry.storageKey)
        let registry = PanelFlagKindRegistry(defaults: defaults)
        XCTAssertEqual(registry.kind(id: "studio")?.color, .lime)
        XCTAssertNil(registry.kind(id: "future"))
        try registry.set(PanelFlagKind(id: "laptop", name: "Laptop", color: .cyan, emoji: nil))
        XCTAssertEqual(registry.kind(id: "studio")?.color, .lime)
        XCTAssertEqual(registry.kind(id: "laptop")?.color, .cyan)
        // The unreadable entry is kept for the build that can read it.
        let raw = try XCTUnwrap(defaults.data(forKey: PanelFlagKindRegistry.storageKey))
        let ids = (try JSONSerialization.jsonObject(with: raw) as? [[String: Any]])?.compactMap { $0["id"] as? String }
        XCTAssertEqual(Set(ids ?? []), ["studio", "future", "laptop"])
    }

    /// The registry remembers when each kind was last raised and how often
    /// (C11H-226); an unregistered id records nothing, and a removed custom
    /// kind's record is dropped on the next raise.
    func testRecordRaiseKeepsLastTimeAndCountForRegisteredKindsOnly() throws {
        let suite = "c11.flagKinds.usage.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = PanelFlagKindRegistry(defaults: defaults)
        try registry.set(PanelFlagKind(id: "deploy", name: "Deploy", color: .orange, emoji: nil))
        XCTAssertNil(registry.usage(id: "deploy"))
        registry.recordRaise(id: "deploy", at: Date(timeIntervalSince1970: 1_000))
        registry.recordRaise(id: "deploy", at: Date(timeIntervalSince1970: 2_000))
        registry.recordRaise(id: "merge-issue", at: Date(timeIntervalSince1970: 1_500))
        registry.recordRaise(id: "nobody", at: Date(timeIntervalSince1970: 3_000))
        XCTAssertEqual(registry.usage(id: "deploy"), .init(lastRaisedAt: Date(timeIntervalSince1970: 2_000), raiseCount: 2))
        XCTAssertEqual(registry.usage(id: "merge-issue")?.raiseCount, 1)
        XCTAssertNil(registry.usage(id: "nobody"))
        try registry.remove(id: "deploy")
        registry.recordRaise(id: "merge-issue", at: Date(timeIntervalSince1970: 4_000))
        XCTAssertNil(registry.usage(id: "deploy"))
        XCTAssertEqual(registry.usage(id: "merge-issue")?.raiseCount, 2)
    }

    /// Every palette token carries a 9 pt badge count in both themes.
    func testEveryPaletteTokenHasReadableInkInBothThemes() {
        XCTAssertEqual(PanelFlagColorToken.allCases.count, 8)
        for token in PanelFlagColorToken.allCases {
            for light in [true, false] {
                let hex = token.hex(lightBackground: light)
                XCTAssertGreaterThanOrEqual(FlagKindInk.contrastWithPreferredInk(hex: hex), 4.5, "\(token) light=\(light)")
            }
        }
        XCTAssertTrue(FlagKindInk.prefersDarkInk(hex: "#FFFFFF"))
        XCTAssertFalse(FlagKindInk.prefersDarkInk(hex: "#000000"))
    }
}
