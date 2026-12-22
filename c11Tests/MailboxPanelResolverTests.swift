import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

final class MailboxPanelResolverTests: XCTestCase {

    private var workspaceId: UUID!
    private var store: PanelMetadataStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Fresh workspace UUID per test keeps us isolated from the shared
        // SurfaceMetadataStore singleton — no other tests use our UUIDs.
        workspaceId = UUID()
        store = PanelMetadataStore.shared
    }

    func testOpenCodeDuplicateSharesOnlyAuthenticatedCurrentOwnerInbox() async {
        let cwd = "/tmp/c11-shared-mailbox-test"
        let store = ConversationStore.shared
        let owner = UUID(), duplicate = UUID(), unrelated = UUID()
        let root = "ses_0fda89a49ffeLHwJXtrxnn4X6g"
        let otherRoot = "ses_0fd8a6fffffe6JzzcloHmtDV0R"
        let pid = Int32(ProcessInfo.processInfo.processIdentifier)
        for panel in [owner, duplicate, unrelated] {
            _ = await store.claim(surfaceId: panel.uuidString, kind: "opencode", cwd: cwd,
                                  placeholderId: "wrapper-claim:\(panel.uuidString)", interactivePID: pid)
        }
        _ = await store.captureDisplayedOpenCodeRoot(surfaceId: owner.uuidString, id: root, cwd: cwd,
                                                    callerPID: pid, routeGeneration: 1)
        _ = await store.captureDisplayedOpenCodeRoot(surfaceId: unrelated.uuidString, id: otherRoot, cwd: cwd,
                                                    callerPID: pid, routeGeneration: 1)
        _ = await store.captureDisplayedOpenCodeRoot(surfaceId: duplicate.uuidString, id: root, cwd: cwd,
                                                    callerPID: pid + 1, routeGeneration: 1)
        let cache = ConversationStorePanelRefCache.shared
        XCTAssertNil(cache.mailboxOwner(surfaceId: duplicate), "an environment-inheriting subprocess cannot mint a shared inbox")
        _ = await store.captureDisplayedOpenCodeRoot(surfaceId: duplicate.uuidString, id: root, cwd: cwd,
                                                    callerPID: pid, routeGeneration: 1)
        XCTAssertEqual(cache.mailboxOwner(surfaceId: duplicate)?.panelID, owner)
        XCTAssertEqual(Set(cache.mailboxOwner(surfaceId: owner)?.members ?? []), Set([owner, duplicate]))
        XCTAssertEqual(cache.mailboxOwner(surfaceId: unrelated)?.panelID, unrelated)
        XCTAssertTrue(cache.beginOpenCodeRouteChange(surfaceId: duplicate, tuiPID: pid, routeGeneration: 2,
                                                    capturesRoot: true, targetID: otherRoot))
        XCTAssertNil(cache.mailboxOwner(surfaceId: duplicate), "route transition revokes alias before the actor runs")
        _ = await store.captureDisplayedOpenCodeRoot(surfaceId: duplicate.uuidString, id: root, cwd: cwd,
                                                    callerPID: pid, routeGeneration: 1)
        XCTAssertNil(cache.mailboxOwner(surfaceId: duplicate), "delayed capture must not restore the old alias")
        _ = await store.captureDisplayedOpenCodeRoot(surfaceId: duplicate.uuidString, id: root, cwd: cwd,
                                                    callerPID: pid, routeGeneration: 2)
        XCTAssertEqual(cache.mailboxOwner(surfaceId: duplicate)?.panelID, owner)
        XCTAssertTrue(cache.beginOpenCodeRouteChange(surfaceId: owner, tuiPID: pid, routeGeneration: 2,
                                                    capturesRoot: false, targetID: otherRoot))
        XCTAssertNil(cache.mailboxOwner(surfaceId: duplicate), "an owner's route transition revokes dependent aliases")
        for panel in [owner, duplicate, unrelated] { await store.clear(surfaceId: panel.uuidString) }
    }

    func testOpenCodeToolRecvKeepsOwnInboxForChildPendingAndMismatchedSharedRoutes() async {
        let conversations = ConversationStore.shared
        let cache = ConversationStorePanelRefCache.shared
        let owner = UUID(), duplicate = UUID(), otherWorkspace = UUID()
        let root = "ses_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(26)
        let child = "ses_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(26)
        let pid = Int32(ProcessInfo.processInfo.processIdentifier)
        let cwd = "/tmp/c11-recv-scope-\(owner.uuidString)"
        let surfaces = [
            MailboxGlobalResolver.PanelRecord(workspaceId: workspaceId, surfaceId: owner, name: "owner"),
            MailboxGlobalResolver.PanelRecord(workspaceId: otherWorkspace, surfaceId: duplicate, name: "duplicate")
        ]
        func recipient(_ panel: UUID, session: String?) -> [String: Any] {
            MailboxPanelResolver.recipientPayload(
                panelID: panel, surfaces: surfaces, sharedOwner: cache.mailboxOwner(surfaceId: panel),
                expectedSession: session, unavailableReason: { _ in nil }
            )
        }
        func assertLocal(_ panel: UUID, workspace: UUID, session: String, file: StaticString = #filePath, line: UInt = #line) {
            let result = recipient(panel, session: session)
            XCTAssertEqual(result["panel_id"] as? String, panel.uuidString, file: file, line: line)
            XCTAssertEqual(result["workspace_id"] as? String, workspace.uuidString, file: file, line: line)
            XCTAssertNil(result["shared_inboxes"], "recv must not widen beyond its own panel", file: file, line: line)
            XCTAssertNil(result["session_id"], file: file, line: line)
        }
        for panel in [owner, duplicate] {
            _ = await conversations.claim(surfaceId: panel.uuidString, kind: "opencode", cwd: cwd,
                                          placeholderId: "wrapper-claim:\(panel.uuidString)", interactivePID: pid)
        }
        // A claimed but unbound v2 panel still has an ordinary readable inbox.
        assertLocal(owner, workspace: workspaceId, session: root)
        _ = await conversations.captureDisplayedOpenCodeRoot(surfaceId: owner.uuidString, id: root, cwd: cwd,
                                                             callerPID: pid, routeGeneration: 1)
        XCTAssertNotNil(cache.mailboxOwner(surfaceId: owner))
        // OPENCODE_SESSION_ID is the executing child tool, not the displayed root.
        assertLocal(owner, workspace: workspaceId, session: child)
        _ = await conversations.captureDisplayedOpenCodeRoot(surfaceId: duplicate.uuidString, id: root, cwd: cwd,
                                                             callerPID: pid, routeGeneration: 1)
        XCTAssertEqual(cache.mailboxOwner(surfaceId: duplicate)?.members.count, 2)
        assertLocal(duplicate, workspace: otherWorkspace, session: child)
        assertLocal(owner, workspace: workspaceId, session: child)
        // Matching root tools, and explicit send resolution without a tool
        // session, still resolve the duplicate to the owner's shared group.
        for session in [root, nil] as [String?] {
            let result = recipient(duplicate, session: session)
            XCTAssertEqual(result["panel_id"] as? String, owner.uuidString)
            XCTAssertEqual((result["shared_inboxes"] as? [[String: String]])?.count, 2)
        }
        XCTAssertTrue(cache.beginOpenCodeRouteChange(surfaceId: owner, tuiPID: pid, routeGeneration: 2,
                                                    capturesRoot: false, targetID: child))
        XCTAssertNil(cache.mailboxOwner(surfaceId: owner))
        assertLocal(owner, workspace: workspaceId, session: root)
        assertLocal(duplicate, workspace: otherWorkspace, session: root)
        for panel in [owner, duplicate] { await conversations.clear(surfaceId: panel.uuidString) }
    }

    // MARK: - Helpers

    private func seedSurface(name: String?, extraMailbox: [String: String] = [:]) -> UUID {
        let surfaceId = UUID()
        var partial: [String: Any] = [:]
        if let name { partial[MetadataKey.title] = name }
        for (key, value) in extraMailbox {
            partial[key] = value
        }
        _ = try? store.setMetadata(
            workspaceId: workspaceId,
            surfaceId: surfaceId,
            partial: partial,
            mode: .merge,
            source: .explicit
        )
        return surfaceId
    }

    private func makeResolver(candidates: [UUID]) -> MailboxPanelResolver {
        MailboxPanelResolver(
            workspaceId: workspaceId,
            metadataStore: store,
            livePanels: { candidates }
        )
    }

    // MARK: - Name → surface

    func testSurfaceIdsByNameMatchesExactTitle() {
        let builder = seedSurface(name: "builder")
        let watcher = seedSurface(name: "watcher")

        let resolver = makeResolver(candidates: [builder, watcher])
        XCTAssertEqual(resolver.surfaceIds(forName: "builder"), [builder])
        XCTAssertEqual(resolver.surfaceIds(forName: "watcher"), [watcher])
    }

    func testSurfaceIdsByNameReturnsEmptyForUnknownName() {
        let builder = seedSurface(name: "builder")
        let resolver = makeResolver(candidates: [builder])
        XCTAssertEqual(resolver.surfaceIds(forName: "unknown"), [])
    }

    func testSurfaceIdsByNameReturnsAllDuplicates() {
        // Shouldn't happen in practice but must not collapse silently —
        // dispatcher logs a warning when count > 1.
        let a = seedSurface(name: "twin")
        let b = seedSurface(name: "twin")
        let resolver = makeResolver(candidates: [a, b])
        let result = Set(resolver.surfaceIds(forName: "twin"))
        XCTAssertEqual(result, [a, b])
    }

    func testSurfaceIdsByNameIgnoresUnnamed() {
        let unnamed = seedSurface(name: nil)
        let resolver = makeResolver(candidates: [unnamed])
        XCTAssertEqual(resolver.surfaceIds(forName: ""), [])
    }

    // MARK: - Surface name

    func testPanelNameReturnsTitle() {
        let surfaceId = seedSurface(name: "my-agent")
        let resolver = makeResolver(candidates: [surfaceId])
        XCTAssertEqual(resolver.panelName(for: surfaceId), "my-agent")
    }

    func testPanelNameReturnsNilWhenNoTitle() {
        let surfaceId = seedSurface(name: nil)
        let resolver = makeResolver(candidates: [surfaceId])
        XCTAssertNil(resolver.panelName(for: surfaceId))
    }

    // MARK: - Mailbox metadata enumeration

    func testEnumeratesUntitledPanelsForExactIdMailRouting() {
        let watcher = seedSurface(
            name: "watcher",
            extraMailbox: [
                "mailbox.delivery": "stdin,watch",
                "mailbox.subscribe": "build.*,deploy.green",
                "mailbox.retention_days": "14",
            ]
        )
        let silent = seedSurface(
            name: "vim",
            extraMailbox: ["mailbox.delivery": "silent"]
        )
        let untitled = seedSurface(name: nil)

        let resolver = makeResolver(candidates: [watcher, silent, untitled])
        let rows = resolver.panelsWithMailboxMetadata()
        let byName = Dictionary(uniqueKeysWithValues: rows.map { ($0.name, $0) })

        XCTAssertEqual(rows.count, 3, "untitled panels remain addressable by UUID")

        let watcherRow = try? XCTUnwrap(byName["watcher"])
        XCTAssertEqual(watcherRow?.delivery, ["stdin", "watch"])
        XCTAssertEqual(watcherRow?.subscribe, ["build.*", "deploy.green"])
        XCTAssertEqual(watcherRow?.retentionDays, 14)

        let silentRow = try? XCTUnwrap(byName["vim"])
        XCTAssertEqual(silentRow?.delivery, ["silent"])
        XCTAssertEqual(silentRow?.subscribe, [])
        XCTAssertNil(silentRow?.retentionDays)

        let untitledRow = try? XCTUnwrap(byName[""])
        XCTAssertEqual(untitledRow?.identity.panelId, untitled)
        let exactMatch = MailboxMatcher.select(
            .id(untitled),
            from: rows,
            identity: { $0.identity }
        )
        XCTAssertEqual(exactMatch.map(\.surfaceId), [untitled])
    }

    func testEnumerateIgnoresNonMailboxKeys() {
        let s = seedSurface(
            name: "mixed",
            extraMailbox: [
                "mailbox.delivery": "stdin",
                "status": "busy",
                "role": "assistant",
            ]
        )
        let resolver = makeResolver(candidates: [s])
        let row = resolver.panelsWithMailboxMetadata().first
        XCTAssertEqual(row?.mailboxKeys.keys.sorted(), ["mailbox.delivery"])
    }

    // MARK: - Stable address / role identity (C11-143)

    func testPanelMetadataExposesAddressAndRole() {
        let s = seedSurface(
            name: "builder-display",
            extraMailbox: [
                "mailbox.address": "01HSTABLEADDR",
                "mailbox.role": "builder",
            ]
        )
        let row = makeResolver(candidates: [s]).panelsWithMailboxMetadata().first
        XCTAssertEqual(row?.address, "01HSTABLEADDR")
        XCTAssertEqual(row?.role, "builder")
        XCTAssertEqual(
            row?.identity,
            MailboxIdentity(
                title: "builder-display",
                address: "01HSTABLEADDR",
                role: "builder",
                panelId: s
            )
        )
    }

    func testPanelMetadataAddressAndRoleNilWhenUnset() {
        let s = seedSurface(name: "title-only")
        let row = makeResolver(candidates: [s]).panelsWithMailboxMetadata().first
        XCTAssertNil(row?.address)
        XCTAssertNil(row?.role)
        XCTAssertEqual(
            row?.identity,
            MailboxIdentity(title: "title-only", address: nil, role: nil, panelId: s)
        )
    }

    func testPanelMetadataRoleDoesNotFallBackToCanonicalRole() {
        // Canonical `role` is NOT a mailbox.* key — role addressing is opt-in
        // via mailbox.role so bare-name resolution stays title-stable.
        let s = seedSurface(name: "agent", extraMailbox: ["role": "reviewer"])
        let row = makeResolver(candidates: [s]).panelsWithMailboxMetadata().first
        XCTAssertNil(row?.role)
    }
}

/// Cross-workspace recipient resolution. Pure — drives `MailboxGlobalResolver`
/// with an injected surface list, no app or metadata store needed.
final class MailboxGlobalResolverTests: XCTestCase {

    private let wsA = UUID()
    private let wsB = UUID()
    private let wsC = UUID()

    private func surface(_ ws: UUID, _ name: String) -> MailboxGlobalResolver.PanelRecord {
        MailboxGlobalResolver.PanelRecord(workspaceId: ws, surfaceId: UUID(), name: name)
    }

    private func surface(
        _ ws: UUID,
        title: String,
        address: String? = nil,
        role: String? = nil
    ) -> MailboxGlobalResolver.PanelRecord {
        MailboxGlobalResolver.PanelRecord(
            workspaceId: ws,
            surfaceId: UUID(),
            name: title,
            address: address,
            role: role
        )
    }

    private func resolver(_ surfaces: [MailboxGlobalResolver.PanelRecord]) -> MailboxGlobalResolver {
        MailboxGlobalResolver(surfaces: { surfaces })
    }

    private func surface(_ ws: UUID, id: UUID, title: String) -> MailboxGlobalResolver.PanelRecord {
        MailboxGlobalResolver.PanelRecord(workspaceId: ws, surfaceId: id, name: title)
    }

    // MARK: - Local-first

    func testLocalMatchWinsOverRemoteSameName() {
        // "Reviewer" exists in both the sender's workspace and a remote one;
        // the local one must win so same-workspace sends never reach out.
        let local = surface(wsA, "Reviewer")
        let remote = surface(wsB, "Reviewer")
        let resolution = resolver([local, remote]).resolve(
            name: "Reviewer",
            senderWorkspaceId: wsA
        )
        XCTAssertEqual(resolution, .unique(workspaceId: wsA, surfaceIds: [local.surfaceId]))
    }

    func testLocalDuplicateNamesFanOut() {
        // Two "Builder" surfaces in the sender's workspace → both delivered.
        let a = surface(wsA, "Builder")
        let b = surface(wsA, "Builder")
        let resolution = resolver([a, b]).resolve(name: "Builder", senderWorkspaceId: wsA)
        guard case let .unique(workspaceId, surfaceIds) = resolution else {
            return XCTFail("expected unique, got \(resolution)")
        }
        XCTAssertEqual(workspaceId, wsA)
        XCTAssertEqual(Set(surfaceIds), [a.surfaceId, b.surfaceId])
    }

    // MARK: - Cross-workspace

    func testResolvesToRemoteWorkspaceWhenNoLocalMatch() {
        // Sender is in wsA; "Reviewer" only lives in wsB → deliver to wsB.
        let remote = surface(wsB, "Reviewer")
        let resolution = resolver([surface(wsA, "Builder"), remote]).resolve(
            name: "Reviewer",
            senderWorkspaceId: wsA
        )
        XCTAssertEqual(resolution, .unique(workspaceId: wsB, surfaceIds: [remote.surfaceId]))
    }

    func testUnknownNameIsUnresolved() {
        let resolution = resolver([surface(wsA, "Builder")]).resolve(
            name: "Nobody",
            senderWorkspaceId: wsA
        )
        XCTAssertEqual(resolution, .unresolved)
    }

    func testExactIdSelectsOneOfDuplicateParentTitlesAcrossWorkspaces() {
        let owner = surface(wsB, id: UUID(), title: "Parent")
        let sameTitle = surface(wsA, id: UUID(), title: "Parent")

        let resolution = resolver([sameTitle, owner]).resolve(
            name: "id:\(owner.surfaceId.uuidString)",
            senderWorkspaceId: wsA
        )

        XCTAssertEqual(resolution, .unique(workspaceId: wsB, surfaceIds: [owner.surfaceId]))
    }

    func testSenderFromUsesExactIdAndResolvesAfterRename() throws {
        let senderId = UUID(uuidString: "00000000-0000-0000-0000-000000000011")!
        let from = try XCTUnwrap(MailboxSenderFrom.value(
            override: nil,
            title: "c11 mailbox send --to lc-claude --body …",
            mailboxAddress: nil,
            panelId: senderId
        ))
        let envelope = try MailboxEnvelope.build(from: from, to: "watcher", body: "reply")
        let renamedSender = surface(wsA, id: senderId, title: "renamed sender")
        let oldTitleCollision = surface(wsB, title: "c11 mailbox send --to lc-claude --body …")
        let reply = try MailboxEnvelope.build(from: "watcher", to: envelope.from, body: "reply")

        XCTAssertEqual(envelope.from, "id:\(senderId.uuidString.lowercased())")
        XCTAssertEqual(
            try XCTUnwrap(MailboxSenderFrom.defaultValue(
                title: "c11 mailbox send --to lc-claude --body …",
                mailboxAddress: "",
                panelId: senderId
            )),
            from
        )
        XCTAssertEqual(
            resolver([oldTitleCollision, renamedSender]).resolve(
                name: try XCTUnwrap(reply.to),
                senderWorkspaceId: wsB
            ),
            .unique(workspaceId: wsA, surfaceIds: [senderId])
        )
    }

    func testSenderFromUsesAddressAndReplyResolvesAfterRenameWithTitleCollision() throws {
        let sender = surface(wsA, title: "original sender title", address: "stable-sender-address")
        let from = try XCTUnwrap(MailboxSenderFrom.value(
            override: nil,
            title: sender.name,
            mailboxAddress: sender.address,
            panelId: sender.surfaceId
        ))
        let envelope = try MailboxEnvelope.build(from: from, to: "watcher", body: "request")
        let renamedSender = MailboxGlobalResolver.PanelRecord(
            workspaceId: wsA,
            surfaceId: sender.surfaceId,
            name: "renamed sender",
            address: sender.address
        )
        // Even a title collision in the replier's own workspace must not
        // override the declared address of the original sender.
        let titleCollision = surface(wsB, title: "stable-sender-address")
        let oldTitleCollision = surface(wsB, title: sender.name)
        let reply = try MailboxEnvelope.build(from: "watcher", to: envelope.from, body: "reply")

        XCTAssertEqual(envelope.from, "stable-sender-address")
        XCTAssertEqual(
            resolver([titleCollision, oldTitleCollision, renamedSender]).resolve(
                name: try XCTUnwrap(reply.to),
                senderWorkspaceId: wsB
            ),
            .unique(workspaceId: wsA, surfaceIds: [sender.surfaceId])
        )
    }

    func testSenderFromExplicitOverrideWinsWithAndWithoutAddress() throws {
        let mailboxAddresses: [String?] = [nil, "stable-sender-address"]
        for mailboxAddress in mailboxAddresses {
            XCTAssertEqual(
                try XCTUnwrap(MailboxSenderFrom.value(
                    override: "caller-selected-from",
                    title: "live shell command title",
                    mailboxAddress: mailboxAddress,
                    panelId: UUID()
                )),
                "caller-selected-from"
            )
        }
    }

    // MARK: - Collision across workspaces

    func testNameInMultipleRemoteWorkspacesIsAmbiguous() {
        // Sender wsA has no "Reviewer"; both wsB and wsC do → ambiguous.
        let b = surface(wsB, "Reviewer")
        let c = surface(wsC, "Reviewer")
        let resolution = resolver([b, c]).resolve(name: "Reviewer", senderWorkspaceId: wsA)
        guard case let .ambiguous(candidates) = resolution else {
            return XCTFail("expected ambiguous, got \(resolution)")
        }
        XCTAssertEqual(Set(candidates.map(\.workspaceId)), [wsB, wsC])
    }

    func testWorkspaceQualifierDisambiguates() {
        let b = surface(wsB, "Reviewer")
        let c = surface(wsC, "Reviewer")
        let resolution = resolver([b, c]).resolve(
            name: "Reviewer",
            senderWorkspaceId: wsA,
            workspaceQualifier: wsC
        )
        XCTAssertEqual(resolution, .unique(workspaceId: wsC, surfaceIds: [c.surfaceId]))
    }

    func testQualifierWithNoMatchIsUnresolved() {
        let b = surface(wsB, "Reviewer")
        let resolution = resolver([b]).resolve(
            name: "Reviewer",
            senderWorkspaceId: wsA,
            workspaceQualifier: wsC
        )
        XCTAssertEqual(resolution, .unresolved)
    }

    // MARK: - Stable address / role (C11-143)

    func testBareNamePrefersAddressOverTitle() {
        // wsA: one surface titled "delegator", a different one whose stable
        // address is "delegator". A bare send to "delegator" must hit the
        // address holder (precedence address > title), not the title holder.
        let titled = surface(wsA, title: "delegator")
        let addressed = surface(wsA, title: "delegator-display", address: "delegator")
        let resolution = resolver([titled, addressed]).resolve(
            name: "delegator",
            senderWorkspaceId: wsA
        )
        XCTAssertEqual(resolution, .unique(workspaceId: wsA, surfaceIds: [addressed.surfaceId]))
    }

    func testBareNamePrefersRoleOverTitle() {
        let titled = surface(wsA, title: "builder")
        let roled = surface(wsA, title: "builder-display", role: "builder")
        let resolution = resolver([titled, roled]).resolve(
            name: "builder",
            senderWorkspaceId: wsA
        )
        XCTAssertEqual(resolution, .unique(workspaceId: wsA, surfaceIds: [roled.surfaceId]))
    }

    func testBareNameAddressBeatsRole() {
        let roled = surface(wsA, title: "r-display", role: "lead")
        let addressed = surface(wsA, title: "a-display", address: "lead")
        let resolution = resolver([roled, addressed]).resolve(
            name: "lead",
            senderWorkspaceId: wsA
        )
        XCTAssertEqual(resolution, .unique(workspaceId: wsA, surfaceIds: [addressed.surfaceId]))
    }

    func testBareNameFallsBackToTitleWhenNoStableIdentity() {
        // Back-compat: only titles set → identical to pre-C11-143 behavior.
        let a = surface(wsA, title: "watcher")
        let resolution = resolver([a]).resolve(name: "watcher", senderWorkspaceId: wsA)
        XCTAssertEqual(resolution, .unique(workspaceId: wsA, surfaceIds: [a.surfaceId]))
    }

    func testSurfaceQualifierMatchesAddressOnly() {
        // `surface:<addr>` resolves only by mailbox.address — a surface merely
        // titled the same is NOT matched.
        let titled = surface(wsA, title: "addr-1")
        let addressed = surface(wsA, title: "real", address: "addr-1")
        let resolution = resolver([titled, addressed]).resolve(
            name: "surface:addr-1",
            senderWorkspaceId: wsA
        )
        XCTAssertEqual(resolution, .unique(workspaceId: wsA, surfaceIds: [addressed.surfaceId]))
    }

    func testRoleQualifierMatchesRoleOnly() {
        let titled = surface(wsA, title: "delegator")
        let roled = surface(wsA, title: "worker", role: "delegator")
        let resolution = resolver([titled, roled]).resolve(
            name: "role:delegator",
            senderWorkspaceId: wsA
        )
        XCTAssertEqual(resolution, .unique(workspaceId: wsA, surfaceIds: [roled.surfaceId]))
    }

    func testSurfaceQualifierAcrossWorkspaceIsAmbiguousWhenSplit() {
        // Address routing still honors local-first / ambiguity. Two remote
        // workspaces each hold the address → ambiguous (no local match).
        let b = surface(wsB, title: "b", address: "shared-addr")
        let c = surface(wsC, title: "c", address: "shared-addr")
        let resolution = resolver([b, c]).resolve(
            name: "surface:shared-addr",
            senderWorkspaceId: wsA
        )
        guard case let .ambiguous(candidates) = resolution else {
            return XCTFail("expected ambiguous, got \(resolution)")
        }
        XCTAssertEqual(Set(candidates.map(\.workspaceId)), [wsB, wsC])
    }

    func testRoleAddressLocalFirstWins() {
        // Same role in local and remote workspace → local wins, unchanged
        // local-first contract.
        let local = surface(wsA, title: "a", role: "delegator")
        let remote = surface(wsB, title: "b", role: "delegator")
        let resolution = resolver([local, remote]).resolve(
            name: "role:delegator",
            senderWorkspaceId: wsA
        )
        XCTAssertEqual(resolution, .unique(workspaceId: wsA, surfaceIds: [local.surfaceId]))
    }

    func testUnknownStableAddressIsUnresolved() {
        let a = surface(wsA, title: "real", address: "addr-1")
        let resolution = resolver([a]).resolve(
            name: "surface:nope",
            senderWorkspaceId: wsA
        )
        XCTAssertEqual(resolution, .unresolved)
    }
}

/// Parser + precedence selector for stable addressing (C11-143). Pure — no
/// store, no app.
final class MailboxAddressTests: XCTestCase {

    // MARK: - parse

    func testParseSurfaceQualifier() {
        XCTAssertEqual(MailboxAddress.parse("surface:01HABC"), .surface("01HABC"))
        XCTAssertEqual(MailboxAddress.parse("tab:01HABC"), .surface("01HABC"))
    }

    // C11-337: `panel:` is canonical; `tab:` and `surface:` stay accepted forever.
    func testParsePanelTabAndSurfaceQualifiersNameTheSameTarget() {
        let panel = MailboxAddress.parse("panel:01HABC")
        XCTAssertEqual(panel, .surface("01HABC"))
        XCTAssertEqual(MailboxAddress.parse("tab:01HABC"), panel)
        XCTAssertEqual(MailboxAddress.parse("surface:01HABC"), panel)
        XCTAssertEqual(MailboxAddress.parse("panel:"), .surface(""))
        // Prefixes are case-sensitive, as `tab:` always was.
        XCTAssertEqual(MailboxAddress.parse("Panel:01HABC"), .name("Panel:01HABC"))
    }

    func testCanonicalRenderUsesPanelPrefix() {
        for raw in ["panel:01HABC", "tab:01HABC", "surface:01HABC"] {
            XCTAssertEqual(MailboxAddress.parse(raw).canonical, "panel:01HABC", raw)
        }
        XCTAssertEqual(MailboxAddress.parse("role:delegator").canonical, "role:delegator")
        XCTAssertEqual(MailboxAddress.parse("watcher").canonical, "watcher")
        XCTAssertEqual(MailboxAddress.parse(MailboxAddress.parse("tab:x").canonical), .surface("x"))
    }

    func testExactPanelIdAddressParsesCanonicallyAndNeverFallsBackToTitle() {
        let panelId = UUID(uuidString: "00000000-0000-0000-0000-000000000011")!
        XCTAssertEqual(MailboxAddress.parse("id:\(panelId.uuidString)"), .id(panelId))
        XCTAssertEqual(
            MailboxAddress.parse("id:\(panelId.uuidString)").canonical,
            "id:\(panelId.uuidString.lowercased())"
        )
        XCTAssertEqual(MailboxAddress.parse("id:not-a-uuid"), .id(nil))

        let sameTitle = MailboxIdentity(title: "Parent", address: nil, role: nil, panelId: panelId)
        XCTAssertEqual(
            MailboxMatcher.select(MailboxAddress.parse("id:not-a-uuid"), from: [sameTitle], identity: { $0 }),
            []
        )
    }

    func testMatcherPanelQualifierSelectsLikeLegacyQualifiers() {
        let addressed = MailboxIdentity(title: "display", address: "addr", role: nil)
        let titled = MailboxIdentity(title: "addr", address: nil, role: nil)
        for raw in ["panel:addr", "tab:addr", "surface:addr"] {
            let selected = MailboxMatcher.select(MailboxAddress.parse(raw), from: [titled, addressed], identity: { $0 })
            XCTAssertEqual(selected, [addressed], raw)
        }
    }

    func testParseRoleQualifier() {
        XCTAssertEqual(MailboxAddress.parse("role:delegator"), .role("delegator"))
    }

    func testParseBareName() {
        XCTAssertEqual(MailboxAddress.parse("watcher"), .name("watcher"))
    }

    func testParseEmptyPayloadAfterPrefixIsHonored() {
        // `surface:` with nothing after it parses as a surface address with an
        // empty payload — which matches nothing, rather than degrading to a
        // bare name that could match a real title.
        XCTAssertEqual(MailboxAddress.parse("surface:"), .surface(""))
        XCTAssertEqual(MailboxAddress.parse("role:"), .role(""))
    }

    func testParseNameContainingColonIsBareUnlessKnownScheme() {
        XCTAssertEqual(MailboxAddress.parse("ci:status"), .name("ci:status"))
    }

    // MARK: - matcher precedence

    private func id(_ title: String?, address: String? = nil, role: String? = nil) -> MailboxIdentity {
        MailboxIdentity(title: title, address: address, role: role)
    }

    private func select(_ raw: String, _ ids: [MailboxIdentity]) -> [MailboxIdentity] {
        MailboxMatcher.select(MailboxAddress.parse(raw), from: ids, identity: { $0 })
    }

    func testMatcherBareNamePrecedenceAddressFirst() {
        let titled = id("x")
        let addressed = id("display", address: "x")
        let roled = id("display2", role: "x")
        XCTAssertEqual(select("x", [titled, addressed, roled]), [addressed])
    }

    func testMatcherBareNameRoleBeforeTitle() {
        let titled = id("x")
        let roled = id("display", role: "x")
        XCTAssertEqual(select("x", [titled, roled]), [roled])
    }

    func testMatcherBareNameTitleFallback() {
        let titled = id("x")
        XCTAssertEqual(select("x", [titled]), [titled])
    }

    func testMatcherSurfaceQualifierIgnoresTitleAndRole() {
        let titled = id("addr")
        let roled = id("display", role: "addr")
        let addressed = id("display2", address: "addr")
        XCTAssertEqual(select("surface:addr", [titled, roled, addressed]), [addressed])
    }

    func testMatcherRoleQualifierIgnoresTitleAndAddress() {
        let titled = id("dele")
        let addressed = id("display", address: "dele")
        let roled = id("display2", role: "dele")
        XCTAssertEqual(select("role:dele", [titled, addressed, roled]), [roled])
    }

    func testMatcherEmptyPayloadMatchesNothing() {
        let addressed = id("display", address: "")
        XCTAssertEqual(select("surface:", [addressed, id("x")]), [])
    }

    func testMatcherFansOutToAllSameAddress() {
        let a = id("d1", address: "shared")
        let b = id("d2", address: "shared")
        XCTAssertEqual(select("surface:shared", [a, b]), [a, b])
    }

    func testMatcherBlankIdentityNeverMatchesBlankQuery() {
        // A surface with an empty title/address is normalized to nil and must
        // not match an (also empty) query.
        let blank = id("", address: nil, role: nil)
        XCTAssertEqual(select("surface:", [blank]), [])
    }

    // MARK: - C11H-360: a linked panel never answers to a local panel's name

    func testGlobalResolverPrefersPanelsOnThisMacForEveryNameForm() {
        let senderWorkspace = UUID(), localWorkspace = UUID()
        let linked = UUID(), local = UUID()
        let surfaces = [
            MailboxGlobalResolver.PanelRecord(workspaceId: senderWorkspace, surfaceId: linked, name: "Watcher",
                                              address: "watch", role: "reviewer", linkedMachine: "studio"),
            MailboxGlobalResolver.PanelRecord(workspaceId: localWorkspace, surfaceId: local, name: "Watcher",
                                              address: "watch", role: "reviewer"),
        ]
        let resolver = MailboxGlobalResolver(surfaces: { surfaces })
        for to in ["Watcher", "watch", "panel:watch", "role:reviewer"] {
            XCTAssertEqual(resolver.resolve(name: to, senderWorkspaceId: senderWorkspace),
                           .unique(workspaceId: localWorkspace, surfaceIds: [local]), to)
        }
        XCTAssertEqual(resolver.resolve(name: "id:\(linked.uuidString)", senderWorkspaceId: senderWorkspace),
                       .unique(workspaceId: senderWorkspace, surfaceIds: [linked]))
        // A linked address loses to a local title too: bare names match here first.
        let mixed = [
            MailboxGlobalResolver.PanelRecord(workspaceId: senderWorkspace, surfaceId: linked, name: "x",
                                              address: "Watcher", linkedMachine: "studio"),
            MailboxGlobalResolver.PanelRecord(workspaceId: localWorkspace, surfaceId: local, name: "Watcher"),
        ]
        XCTAssertEqual(MailboxGlobalResolver(surfaces: { mixed }).resolve(name: "Watcher", senderWorkspaceId: senderWorkspace),
                       .unique(workspaceId: localWorkspace, surfaceIds: [local]))
    }

    func testGlobalResolverIgnoresALinkedPanelsTerminalTitle() {
        let workspace = UUID(), linked = UUID()
        let osc = [MailboxGlobalResolver.PanelRecord(workspaceId: workspace, surfaceId: linked, name: "reviewer",
                                                     linkedMachine: "studio", titleFromOSC: true)]
        XCTAssertEqual(MailboxGlobalResolver(surfaces: { osc }).resolve(name: "reviewer", senderWorkspaceId: workspace), .unresolved)
        let named = [MailboxGlobalResolver.PanelRecord(workspaceId: workspace, surfaceId: linked, name: "reviewer",
                                                       linkedMachine: "studio")]
        XCTAssertEqual(MailboxGlobalResolver(surfaces: { named }).resolve(name: "reviewer", senderWorkspaceId: workspace),
                       .unique(workspaceId: workspace, surfaceIds: [linked]), "alone with an operator-set name, still reachable")
    }
}

// MARK: - C11H-445: mail on by default for agents with a doorbell

extension MailboxPanelResolverTests {
    private func policy(_ delivery: String?, doorbell: String? = nil, kind: String?) -> MailboxDeliveryPolicy.Effective {
        MailboxDeliveryPolicy.effective(delivery: delivery, doorbell: doorbell, agentKind: kind)
    }

    func testDeliveryDefaultsToStdinForEveryHarnessWithAReaderOrNativeRoute() {
        for kind in ["claude-code", "claude", "codex", "grok", "opencode", "pi", "omp", "dsh", " Codex "] {
            XCTAssertEqual(policy(nil, kind: kind), .init(handlers: ["stdin"], source: .default), kind)
        }
        for kind in ["copilot", "shell", "unknown", "", nil] as [String?] {
            XCTAssertEqual(policy(nil, kind: kind), .init(handlers: [], source: .none), kind ?? "nil")
        }
    }

    func testAPanelsOwnDeliveryWinsVerbatim() {
        XCTAssertEqual(policy("silent", kind: "claude-code"), .init(handlers: ["silent"], source: .explicit))
        XCTAssertEqual(policy("stdin", kind: nil), .init(handlers: ["stdin"], source: .explicit))
        XCTAssertEqual(policy("stdin, silent", kind: "shell").handlers, ["stdin", "silent"])
        // `off` and `none` run no handler, and are never an unknown handler.
        for word in ["off", "OFF", " none "] {
            let effective = policy(word, kind: "claude-code")
            XCTAssertEqual(effective, .init(handlers: [], source: .explicit), word)
            XCTAssertEqual(effective.value, "off")
            XCTAssertFalse(effective.includesStdin)
        }
        // An empty value reads as unset, so the default comes back.
        XCTAssertEqual(policy("  ", kind: "pi"), .init(handlers: ["stdin"], source: .default))
    }

    func testDoorbellOffWithholdsTheDefaultButNotAnExplicitValue() {
        XCTAssertEqual(policy(nil, doorbell: "off", kind: "claude-code"), .init(handlers: [], source: .doorbellOff))
        XCTAssertEqual(policy(nil, doorbell: "on", kind: "claude-code").source, .default)
        // The doorbell's own `doorbell=off` hold still applies to this panel.
        XCTAssertEqual(policy("stdin", doorbell: "off", kind: "claude-code"), .init(handlers: ["stdin"], source: .explicit))
    }

    func testResolverAppliesTheDefaultFromTheLiveAgentKind() throws {
        let declared = UUID(), exited = UUID(), remote = UUID(), shell = UUID(), optedOut = UUID()
        for (panel, partial) in [
            (declared, [MetadataKey.title: "declared", MetadataKey.terminalType: "claude-code"]),
            (exited, [MetadataKey.title: "exited", MetadataKey.terminalType: "codex"]),
            (remote, [MetadataKey.title: "remote"]),
            (shell, [MetadataKey.title: "shell"]),
            (optedOut, [MetadataKey.title: "opted-out", MetadataKey.terminalType: "grok", "mailbox.delivery": "off"]),
        ] as [(UUID, [String: Any])] {
            _ = try store.setMetadata(workspaceId: workspaceId, surfaceId: panel, partial: partial,
                                      mode: .merge, source: .explicit)
        }
        let resolver = MailboxPanelResolver(
            workspaceId: workspaceId,
            detectedKinds: { [exited: "shell", remote: "grok"] },
            livePanels: { [declared, exited, remote, shell, optedOut] }
        )
        let byId = Dictionary(uniqueKeysWithValues: resolver.panelsWithMailboxMetadata().map { ($0.surfaceId, $0) })
        XCTAssertEqual(byId[declared]?.delivery, ["stdin"], "a launch-agent seat's declared kind is enough")
        XCTAssertEqual(byId[declared]?.deliveryEffective.source, .default)
        XCTAssertEqual(byId[exited]?.delivery, [], "a shell once the agent exits")
        XCTAssertEqual(byId[remote]?.delivery, ["stdin"], "a remote agent hc names")
        XCTAssertEqual(byId[shell]?.delivery, [], "a plain shell")
        XCTAssertEqual(byId[optedOut]?.deliveryEffective, .init(handlers: [], source: .explicit))
    }
}

// MARK: - C11H-445: an alias and a direct send agree on a shared owner's delivery

extension MailboxPanelResolverTests {
    /// A shared OpenCode owner whose declared kind is stale (`copilot`) and
    /// whose detected kind is live (`opencode`), no delivery set: a send to the
    /// owner and a send through its duplicate view pick the same delivery,
    /// from the owner's live kind, wherever the owner is.
    func testAnAliasAndADirectSendAgreeOnTheOwnersLiveKind() throws {
        let ownerWorkspace = UUID(), owner = UUID(), alias = UUID()
        _ = try store.setMetadata(workspaceId: ownerWorkspace, surfaceId: owner,
            partial: [MetadataKey.title: "owner", MetadataKey.terminalType: "copilot"], mode: .merge, source: .explicit)
        _ = try store.setMetadata(workspaceId: workspaceId, surfaceId: alias,
            partial: [MetadataKey.title: "duplicate", MetadataKey.terminalType: "opencode"], mode: .merge, source: .explicit)

        let direct = MailboxPanelResolver(workspaceId: ownerWorkspace, detectedKinds: { [owner: "opencode"] },
                                          livePanels: { [owner] })
        let ownerRecord = try XCTUnwrap(direct.panelsWithMailboxMetadata().first)

        let viaAlias = MailboxPanelResolver(
            workspaceId: workspaceId,
            canonicalOwner: { $0 == alias ? (owner, ownerWorkspace) : nil },
            detectedKindAnywhere: { $0 == owner ? "opencode" : nil },
            livePanels: { [alias] })
        let aliasRecord = try XCTUnwrap(viaAlias.panelsWithMailboxMetadata().first)
        let canonical = viaAlias.canonicalRecipient(aliasRecord)

        XCTAssertEqual(canonical.surfaceId, owner)
        XCTAssertEqual(ownerRecord.deliveryEffective, .init(handlers: ["stdin"], source: .default))
        XCTAssertEqual(canonical.deliveryEffective, ownerRecord.deliveryEffective)

        // The owner's detection is what counts, never the alias's kind.
        let ownerShell = MailboxPanelResolver(
            workspaceId: workspaceId,
            canonicalOwner: { $0 == alias ? (owner, ownerWorkspace) : nil },
            detectedKindAnywhere: { $0 == owner ? "shell" : nil },
            livePanels: { [alias] })
        let shellCanonical = ownerShell.canonicalRecipient(try XCTUnwrap(ownerShell.panelsWithMailboxMetadata().first))
        XCTAssertEqual(shellCanonical.deliveryEffective.source, .none)
    }
}

/// C11-586: in a workspace a mailbox address names one open panel, and the
/// mailbox identity an agent gave its panel follows that agent.
final class MailboxIdentityTests: XCTestCase {
    private let workspaceA = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
    private let workspaceB = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
    private let panelA = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    private let panelB = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
    private let sessionA = "abc12345-ef67-890a-bcde-f0123456789a"
    private let sessionB = "ddd11111-2222-3333-4444-555566667777"
    private let address = MetadataKey.mailboxAddress
    /// The first agent process in the panel, and one that starts after
    /// everything the test has set so far.
    private let firstAgent = "pid:4100:1000"
    private var secondAgent: String { laterAgent(5200) }
    private func laterAgent(_ pid: Int, startedAt: Date = Date().addingTimeInterval(60)) -> String {
        "pid:\(pid):\(UInt64(startedAt.timeIntervalSince1970 * 1_000_000))"
    }

    private func set(_ store: PanelMetadataStore, _ workspace: UUID, _ panel: UUID,
                     _ values: [String: Any]) throws -> PanelMetadataStore.WriteResult {
        try store.setMetadata(workspaceId: workspace, surfaceId: panel, partial: values, mode: .merge, source: .explicit)
    }

    private func values(_ store: PanelMetadataStore, _ workspace: UUID, _ panel: UUID) -> [String: Any] {
        store.getMetadata(workspaceId: workspace, surfaceId: panel).metadata
    }

    private func report(_ store: ConversationStore, _ id: String, agent: String?, at seconds: TimeInterval,
                        source: CaptureSource = .hook, cleared: Bool = false) async {
        await store.push(surfaceId: panelA.uuidString, kind: "claude-code", id: id, source: source,
                         cwd: "/Users/test/proj", capturedAt: Date(timeIntervalSince1970: seconds),
                         agentRun: agent, sameAgentProcess: cleared)
    }

    private func held(_ store: ConversationStore) async -> [HeldMailboxIdentity] {
        await store.snapshot()[panelA.uuidString]?.heldMailboxIdentities ?? []
    }

    /// A panel with an agent whose conversation is known, and the mailbox
    /// identity that agent set.
    private func seat(conversation: String = "abc12345-ef67-890a-bcde-f0123456789a",
                      agent: String? = "pid:4100:1000") async throws -> (ConversationStore, PanelMetadataStore) {
        let metadata = PanelMetadataStore()
        let store = ConversationStore()
        await store.setIdentityMetadataForTesting(metadata)
        await report(store, conversation, agent: agent, at: 1_000)
        _ = try set(metadata, workspaceA, panelA,
                    [address: "captain", "mailbox.delivery": "stdin", "mailbox.role": "lead", "title": "Lead"])
        return (store, metadata)
    }

    // MARK: One address, one open panel in a workspace

    /// The panel that sets an address last holds it. The panel of the same
    /// workspace that held it before no longer does, and the reply names it.
    func testThePanelThatSetsAnAddressLastIsItsOnlyHolderInItsWorkspace() throws {
        let store = PanelMetadataStore()
        let first = try set(store, workspaceA, panelA, [address: "captain", "mailbox.delivery": "stdin", "title": "Old seat"])
        XCTAssertTrue(first.mailboxAddressTakenFrom.isEmpty)
        let second = try set(store, workspaceA, panelB, [address: "captain"])
        XCTAssertEqual(second.mailboxAddressTakenFrom,
                       [PanelMetadataStore.MailboxAddressHolder(workspaceId: workspaceA, surfaceId: panelA, title: "Old seat")])
        XCTAssertNil(values(store, workspaceA, panelA)[address], "the older panel no longer answers to it")
        XCTAssertEqual(values(store, workspaceA, panelB)[address] as? String, "captain")
        XCTAssertEqual(values(store, workspaceA, panelA)["mailbox.delivery"] as? String, "stdin", "only the address moves")
    }

    /// The same address in two workspaces is two seats: a send prefers its
    /// own workspace, so neither claim takes the other's.
    func testTheSameAddressInAnotherWorkspaceIsLeftAlone() throws {
        let store = PanelMetadataStore()
        _ = try set(store, workspaceA, panelA, [address: "captain"])
        let other = try set(store, workspaceB, panelB, [address: "captain"])
        XCTAssertTrue(other.mailboxAddressTakenFrom.isEmpty)
        XCTAssertEqual(values(store, workspaceA, panelA)[address] as? String, "captain")
        XCTAssertEqual(values(store, workspaceB, panelB)[address] as? String, "captain")
    }

    /// What a claim leaves alone: its own panel, another address, and a
    /// role, which is the handle several panels may share.
    func testAClaimTakesOnlyItsOwnAddressFromOtherPanels() throws {
        let store = PanelMetadataStore()
        _ = try set(store, workspaceA, panelA, [address: "captain", "mailbox.role": "reviewer"])
        let again = try set(store, workspaceA, panelA, [address: "captain"])
        XCTAssertTrue(again.mailboxAddressTakenFrom.isEmpty, "a panel does not take its address from itself")
        let other = try set(store, workspaceA, panelB, [address: "mate", "mailbox.role": "reviewer"])
        XCTAssertTrue(other.mailboxAddressTakenFrom.isEmpty)
        XCTAssertEqual(values(store, workspaceA, panelA)[address] as? String, "captain")
        XCTAssertEqual(values(store, workspaceA, panelA)["mailbox.role"] as? String, "reviewer")
        XCTAssertEqual(values(store, workspaceA, panelB)["mailbox.role"] as? String, "reviewer")
    }

    /// A seat that declares its address again takes it back from a panel a
    /// restore put it on, even though its own value did not change.
    func testDeclaringAnAddressAgainTakesItFromAPanelARestorePutItOn() throws {
        let store = PanelMetadataStore()
        _ = try set(store, workspaceA, panelA, [address: "captain"])
        store.restoreFromSnapshot(workspaceId: workspaceA, surfaceId: panelB, values: [address: "captain"], sources: [:])
        XCTAssertEqual(values(store, workspaceA, panelA)[address] as? String, "captain", "a restore claims nothing")
        let again = try set(store, workspaceA, panelA, [address: "captain"])
        XCTAssertEqual(again.mailboxAddressTakenFrom.map(\.surfaceId), [panelB])
        XCTAssertNil(values(store, workspaceA, panelB)[address])
    }

    // MARK: The same agent, another conversation

    /// An agent that clears its context is the same seat: a new session id
    /// from the process already running in the panel keeps the panel's
    /// mailbox identity, so its mail still reaches it.
    func testAnAgentThatClearsItsContextKeepsItsAddress() async throws {
        let (store, metadata) = try await seat()
        // Claude ends the old session, then starts the new one.
        try await Task.sleep(nanoseconds: 5_000_000)
        await store.push(surfaceId: panelA.uuidString, kind: "claude-code", id: sessionA, source: .hook,
                         capturedAt: Date(), state: .unknown, sessionEnded: true)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain")
        await report(store, sessionB, agent: firstAgent, at: 2_000)
        let after = values(metadata, workspaceA, panelA)
        XCTAssertEqual(after[address] as? String, "captain")
        XCTAssertEqual(after["mailbox.delivery"] as? String, "stdin")
        XCTAssertEqual(after["mailbox.role"] as? String, "lead")
        let active = await store.active(for: panelA.uuidString)
        XCTAssertEqual(active?.id, sessionB)
        let kept = await held(store)
        XCTAssertTrue(kept.isEmpty)
    }

    /// Claude says a session began by `clear`: that is the running process
    /// by definition, whether or not either report named its process.
    func testAClearedSessionKeepsItsAddressEvenWhenNoProcessWasNamed() async throws {
        let (store, metadata) = try await seat(agent: nil)
        await report(store, sessionB, agent: nil, at: 2_000, cleared: true)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain")
        // And a later clear of that session is still the same agent.
        await report(store, sessionA, agent: nil, at: 3_000, cleared: true)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain")
        let active = await store.active(for: panelA.uuidString)
        XCTAssertEqual(active?.id, sessionA)
    }

    /// A `clear` from a process other than the one the panel's conversation
    /// belongs to: the panel's conversation is a stale one, and this is a
    /// new agent.
    func testAClearFromAnotherNamedProcessIsAnotherAgent() async throws {
        let (store, metadata) = try await seat()
        await report(store, sessionB, agent: secondAgent, at: 2_000, cleared: true)
        XCTAssertNil(values(metadata, workspaceA, panelA)[address])
        let kept = await held(store)
        XCTAssertEqual(kept.map(\.id), [sessionA])
    }

    // MARK: Another agent in the panel

    /// When another agent process reports in a panel, the mailbox identity
    /// on it was the previous agent's. It leaves the panel and is kept with
    /// that agent's conversation; the new agent sets its own.
    func testAnotherAgentInThePanelDoesNotAnswerToThePreviousAgentsAddress() async throws {
        let (store, metadata) = try await seat()
        await report(store, sessionB, agent: secondAgent, at: 2_000)
        let after = values(metadata, workspaceA, panelA)
        XCTAssertNil(after[address])
        XCTAssertNil(after["mailbox.delivery"])
        XCTAssertNil(after["mailbox.role"])
        XCTAssertEqual(after["title"] as? String, "Lead", "only mailbox identity is the agent's to lose")
        let kept = await held(store)
        XCTAssertEqual(kept.map(\.id), [sessionA])
        XCTAssertEqual(kept.first?.keys[address], "captain")
    }

    /// The new agent sets its own identity; when the first agent's
    /// conversation is later resumed in that panel, each gets its own back.
    func testEachAgentsIdentityIsKeptWithItsOwnConversation() async throws {
        let (store, metadata) = try await seat()
        await report(store, sessionB, agent: secondAgent, at: 2_000)
        _ = try set(metadata, workspaceA, panelA, [address: "mate"])
        await report(store, sessionA, agent: laterAgent(6300), at: 3_000)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain")
        XCTAssertEqual(values(metadata, workspaceA, panelA)["mailbox.delivery"] as? String, "stdin")
        let kept = await held(store)
        XCTAssertEqual(kept.map(\.id), [sessionB])
        XCTAssertEqual(kept.first?.keys, [address: "mate"])
    }

    /// The same conversation reporting again (a compaction, a resume) is the
    /// same agent, a scrape's guess at another id is not a report, and an
    /// agent with no known process is not assumed to be the one before it.
    func testWhatCountsAsAnotherAgent() async throws {
        let (store, metadata) = try await seat()
        await report(store, sessionA.uppercased(), agent: secondAgent, at: 2_000)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain", "the same conversation, resumed")
        func ref(_ id: String, via: CaptureSource, kind: String = "claude-code", placeholder: Bool = false,
                 agent: String? = nil, payload: [String: PersistedJSONValue]? = nil, at: Date = Date()) -> ConversationRef {
            var ref = ConversationRef(kind: kind, id: id, placeholder: placeholder, capturedAt: at, capturedVia: via,
                                      state: .alive, payload: payload)
            ref.agentRun = agent
            return ref
        }
        /// "previous>current" for a new agent, nil for no move.
        func move(_ old: ConversationRef?, _ new: ConversationRef?) -> String? {
            guard case .newAgent(_, let previous, let current, _) = MailboxIdentityTransition.between(old, new) else { return nil }
            return "\(previous)>\(current ?? "launch")"
        }
        let old = ref(sessionA, via: .hook, agent: firstAgent)
        let another = "\(sessionA)>\(sessionB)"
        XCTAssertNil(move(old, ref(sessionB, via: .hook, agent: firstAgent)), "one process, another conversation")
        XCTAssertEqual(move(old, ref(sessionB, via: .hook, agent: secondAgent)), another)
        XCTAssertEqual(move(old, ref(sessionB, via: .hook)), another, "an unnamed process is not known to be the same")
        XCTAssertEqual(move(ref(sessionA, via: .hook), ref(sessionB, via: .hook)), another)
        // One process whose start time could be read once and not the other time.
        XCTAssertNil(move(ref(sessionA, via: .hook, agent: "pid:4100"), ref(sessionB, via: .hook, agent: firstAgent)))
        XCTAssertEqual(move(ref(sessionA, via: .hook, agent: "pid:4101"), ref(sessionB, via: .hook, agent: firstAgent)), another)
        // A conversation recorded without its process (an older build): the
        // process reporting now was already running then, so it is that agent.
        XCTAssertNil(move(ref(sessionA, via: .hook), ref(sessionB, via: .hook, agent: laterAgent(4300, startedAt: Date().addingTimeInterval(-3_600)))))
        XCTAssertEqual(move(ref(sessionA, via: .hook), ref(sessionB, via: .hook, agent: secondAgent)), another)
        XCTAssertNil(move(old, ref(sessionB, via: .scrape, agent: firstAgent)))
        XCTAssertNil(move(nil, ref(sessionB, via: .hook)), "a panel may be given its address before its first agent reports")
        XCTAssertNil(move(ref("claim-1", via: .wrapperClaim, placeholder: true), old))
        XCTAssertNil(move(old, nil))
        // Codex and OpenCode claim the panel at every launch. With no claim
        // between two ids, one process changed conversation.
        let codex = ref(sessionA, via: .runtimeEnv, kind: "codex")
        XCTAssertNil(move(codex, ref(sessionB, via: .runtimeEnv, kind: "codex")))
        // A launch that replaces the conversation is a new agent process,
        // of the same kind or another. What it reports afterwards moves
        // nothing: the keys on the panel by then are its own.
        let launch = ref("claim-2", via: .wrapperClaim, kind: "codex", placeholder: true,
                         payload: [ConversationLifecyclePayloadKey.invalidatedConversationID: .string(sessionA)])
        XCTAssertEqual(move(codex, launch), "\(sessionA)>launch")
        XCTAssertEqual(move(old, launch), "\(sessionA)>launch")
        XCTAssertNil(move(launch, codex))
        XCTAssertNil(move(launch, ref(sessionB, via: .runtimeEnv, kind: "codex")))
        // An agent that let go of its conversation without ending (OpenCode
        // showing no session) is still that agent when it shows one again;
        // the next launch in the panel, or another kind of agent, is not.
        let then = Date(timeIntervalSince1970: 5_000)
        let unbound = ref("unbound-1", via: .hook, kind: "opencode", placeholder: true,
                          payload: [ConversationLifecyclePayloadKey.invalidatedConversationID: .string(sessionA)], at: then)
        func opencodeLaunch(_ at: Date) -> ConversationRef {
            ref("claim-3", via: .wrapperClaim, kind: "opencode", placeholder: true, at: at)
        }
        XCTAssertNil(move(unbound, ref(sessionB, via: .hook, kind: "opencode")))
        XCTAssertEqual(move(unbound, opencodeLaunch(then.addingTimeInterval(1))), "\(sessionA)>launch")
        XCTAssertNil(move(unbound, opencodeLaunch(then.addingTimeInterval(-1))), "a claim from before it let go")
        XCTAssertEqual(move(unbound, ref(sessionB, via: .hook)), another)
    }

    /// An agent whose process is running has not been replaced, whatever is
    /// launched or reported in its panel: a run from its own tools, an agent
    /// nested in its terminal, a report that names no process.
    func testAnAgentThatIsStillRunningKeepsItsIdentity() async throws {
        let (store, metadata) = try await seat()
        let previous = JournalOwnerRecovery.replaceProcessProbeForTesting { pid in
            pid == 4100 ? MailboxAgentForeground.ProcessTerminalInfo(
                processGroup: 4100, terminalForegroundGroup: 4100, terminalDevice: 1, isZombie: false, startTime: 1000) : nil
        }
        defer { JournalOwnerRecovery.replaceProcessProbeForTesting(previous) }
        let surface = panelA.uuidString
        // Its report names no process (a hook recovered later).
        await report(store, sessionB, agent: nil, at: 2_000)
        var active = await store.active(for: surface)
        XCTAssertEqual(active?.id, sessionB)
        XCTAssertEqual(active?.agentRun, firstAgent, "the running agent's own report")
        // So does its session bridge, after a cleared context.
        await store.captureClaudeBridgeSession(surfaceId: surface, sessionID: sessionA, isCurrent: { true })
        active = await store.active(for: surface)
        XCTAssertEqual(active?.id, sessionA)
        XCTAssertEqual(active?.agentRun, firstAgent)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain")
        // Its tool runs another kind of agent, whose wrapper claims the panel.
        await store.claim(surfaceId: surface, kind: "codex", cwd: "/Users/test/proj", placeholderId: "launch-1",
                          capturedAt: Date(), expiresAt: nil)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain")
        XCTAssertEqual(values(metadata, workspaceA, panelA)["mailbox.delivery"] as? String, "stdin")
        let kept = await held(store)
        XCTAssertTrue(kept.isEmpty)
    }

    /// The operator resumes a saved conversation in a panel another agent
    /// used since. That agent's keys are held with its conversation, and the
    /// resumed one gets its own back: the saved conversation's old process
    /// says nothing about when the other agent's keys were set.
    func testAnOperatorResumeOverAnotherAgentGivesEachItsOwnIdentity() async throws {
        let (store, metadata) = try await seat()
        let surface = panelA.uuidString
        let known = await store.active(for: surface)
        let saved = try XCTUnwrap(known)
        await report(store, sessionB, agent: secondAgent, at: 2_000)
        _ = try set(metadata, workspaceA, panelA, [address: "mate"])
        await store.restoreForOperatorResume(surfaceId: surface, ref: saved)
        XCTAssertNil(values(metadata, workspaceA, panelA)[address], "the other agent's address left with it")
        await store.returnHeldMailboxIdentity(surfaceId: surface)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain")
        let kept = await held(store)
        XCTAssertEqual(kept.map(\.id), [sessionB])
        XCTAssertEqual(kept.first?.keys, [address: "mate"])
    }

    /// Loading saved conversations is not an agent arriving: a live agent's
    /// report that landed first keeps the keys it set.
    func testLoadingSavedConversationsMovesNoIdentity() async throws {
        let (store, metadata) = try await seat(conversation: sessionB)
        let saved = ConversationRef(kind: "claude-code", id: sessionA, capturedVia: .hook, state: .suspended)
        _ = await store.seed(from: [panelA.uuidString: PanelConversations(active: saved, history: [])])
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain")
        let kept = await held(store)
        XCTAssertTrue(kept.isEmpty)
    }

    /// A launch that replaces the panel's conversation takes the previous
    /// agent's identity at once, so the new agent never receives its mail
    /// and the address the new agent then sets is not touched by its first
    /// report. The previous conversation, picked again, gets its own back.
    func testALaunchThatReplacesTheConversationHoldsThePreviousAgentsIdentity() async throws {
        let metadata = PanelMetadataStore()
        let store = ConversationStore()
        await store.setIdentityMetadataForTesting(metadata)
        let surface = panelA.uuidString
        await store.claim(surfaceId: surface, kind: "codex", cwd: "/Users/test/proj", placeholderId: "launch-1",
                          capturedAt: Date(timeIntervalSince1970: 900), expiresAt: nil)
        _ = await store.captureRuntimeEnv(surfaceId: surface, id: sessionA, cwd: "/Users/test/proj",
                                          capturedAt: Date(timeIntervalSince1970: 1_000))
        _ = try set(metadata, workspaceA, panelA, [address: "captain", "mailbox.delivery": "stdin"])
        await store.claim(surfaceId: surface, kind: "codex", cwd: "/Users/test/proj", placeholderId: "launch-2",
                          capturedAt: Date().addingTimeInterval(1), expiresAt: nil)
        XCTAssertNil(values(metadata, workspaceA, panelA)[address], "the new agent does not get the old one's mail")
        _ = try set(metadata, workspaceA, panelA, [address: "mate"])
        _ = await store.captureRuntimeEnv(surfaceId: surface, id: sessionB, cwd: "/Users/test/proj")
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "mate", "its own address survives its first report")
        var kept = await held(store)
        XCTAssertEqual(kept.map(\.id), [sessionA])
        // The operator picks the first conversation again in that process.
        _ = await store.captureRuntimeEnv(surfaceId: surface, id: sessionA, cwd: "/Users/test/proj")
        XCTAssertEqual(values(metadata, workspaceA, panelA)["mailbox.delivery"] as? String, "stdin")
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "mate", "a key set since stays as set")
        kept = await held(store)
        XCTAssertTrue(kept.isEmpty)
    }

    /// Only what the previous agent can have set is its own: a key set
    /// after it ended, or after the new agent process started, stays.
    func testAKeySetAfterThePreviousAgentWasGoneIsNotItsOwn() async throws {
        // The previous agent ended; the panel is then given an address for
        // the agent about to start in it.
        var (store, metadata) = try await seat()
        await store.push(surfaceId: panelA.uuidString, kind: "claude-code", id: sessionA, source: .hook,
                         capturedAt: Date(), state: .unknown, sessionEnded: true)
        try await Task.sleep(nanoseconds: 5_000_000)
        _ = try set(metadata, workspaceA, panelA, [address: "mate"])
        await report(store, sessionB, agent: secondAgent, at: 3_000)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "mate")
        XCTAssertNil(values(metadata, workspaceA, panelA)["mailbox.delivery"], "what the previous agent set still leaves")
        var kept = await held(store)
        XCTAssertEqual(kept.first?.keys, ["mailbox.delivery": "stdin", "mailbox.role": "lead"])

        // The previous agent died unseen; the new one set its address
        // before its own first report landed.
        (store, metadata) = try await seat()
        try await Task.sleep(nanoseconds: 5_000_000)
        let started = Date()
        try await Task.sleep(nanoseconds: 5_000_000)
        _ = try set(metadata, workspaceA, panelA, [address: "mate"])
        await report(store, sessionB, agent: laterAgent(5200, startedAt: started), at: 3_000)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "mate")
        XCTAssertNil(values(metadata, workspaceA, panelA)["mailbox.role"])
        kept = await held(store)
        XCTAssertEqual(kept.first?.keys, ["mailbox.delivery": "stdin", "mailbox.role": "lead"])

        // The panel is given the same address again for the agent about to
        // start in it: declared again, it is a fresh declaration.
        (store, metadata) = try await seat()
        await store.push(surfaceId: panelA.uuidString, kind: "claude-code", id: sessionA, source: .hook,
                         capturedAt: Date(), state: .unknown, sessionEnded: true)
        try await Task.sleep(nanoseconds: 5_000_000)
        _ = try set(metadata, workspaceA, panelA, [address: "captain"])
        await report(store, sessionB, agent: secondAgent, at: 3_000)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain")
        XCTAssertNil(values(metadata, workspaceA, panelA)["mailbox.delivery"])
    }

    /// A Claude run an agent starts from its own tools is not its panel's
    /// conversation. The wrapper names the agent it was started under, for
    /// a run that does not read its terminal.
    func testARunAnAgentStartedIsNotThePanelsConversation() {
        func nested(_ environment: [String: String]) -> Bool {
            ClaudeHookMapping.isRunUnderPanelAgent(environment: environment)
        }
        XCTAssertTrue(nested(["CMUX_CLAUDE_PID": "4242", "C11_AGENT_PARENT_PID": "4100"]))
        XCTAssertFalse(nested(["CMUX_CLAUDE_PID": "4100", "C11_AGENT_INTERACTIVE_PID": "4100"]), "the agent itself")
        XCTAssertFalse(nested(["CMUX_CLAUDE_PID": "4242"]), "a run in a plain shell")
        XCTAssertFalse(nested(["CMUX_CLAUDE_PID": "4242", "C11_AGENT_PARENT_PID": "x"]))
        XCTAssertFalse(nested(["CMUX_CLAUDE_PID": "4242", "C11_AGENT_PARENT_PID": "4100", "C11_AGENT_INTERACTIVE_PID": "4242"]),
                       "an interactive launch is its panel's agent")
        XCTAssertEqual(ClaudeHookMapping.interactiveAgentPID(environment: ["C11_AGENT_INTERACTIVE_PID": " 4100 "]), 4100)
        XCTAssertNil(ClaudeHookMapping.interactiveAgentPID(environment: ["C11_AGENT_INTERACTIVE_PID": "1"]))
    }

    // MARK: A resume recovery skipped

    /// Recovery did not resume the panel's conversation: no agent there
    /// answers to its identity, so the panel stops answering to it. The
    /// identity comes back when that same conversation reports there again.
    func testASkippedResumeTakesMailboxIdentityOffThePanelUntilThatConversationReturns() async throws {
        let (store, metadata) = try await seat()
        let taken = await store.holdMailboxIdentity(surfaceId: panelA.uuidString, skippedConversationId: sessionA)
        XCTAssertEqual(taken, [address: "captain", "mailbox.delivery": "stdin", "mailbox.role": "lead"])
        let skipped = values(metadata, workspaceA, panelA)
        XCTAssertNil(skipped[address], "a fresh agent in this panel must not inherit the address")
        XCTAssertNil(skipped["mailbox.delivery"])
        let kept = await held(store)
        XCTAssertEqual(kept.map(\.id), [sessionA])
        XCTAssertEqual(kept.first?.keys[address], "captain")

        // A scrape that finds the session on disk is not the agent reporting.
        await report(store, sessionA, agent: nil, at: 2_500, source: .scrape)
        XCTAssertNil(values(metadata, workspaceA, panelA)[address])
        // The operator resumes it in place; the resumed session reports.
        await report(store, sessionA, agent: secondAgent, at: 3_000)
        let back = values(metadata, workspaceA, panelA)
        XCTAssertEqual(back[address] as? String, "captain")
        XCTAssertEqual(back["mailbox.delivery"] as? String, "stdin")
        XCTAssertEqual(back["mailbox.role"] as? String, "lead")
        let after = await held(store)
        XCTAssertTrue(after.isEmpty)
    }

    /// c11 typed the resume of a kept conversation and the terminal took
    /// it: its identity goes back without waiting for a report, which some
    /// agents never send.
    func testATypedResumeGivesAKeptConversationItsIdentityBack() async throws {
        let (store, metadata) = try await seat()
        await store.holdMailboxIdentity(surfaceId: panelA.uuidString, skippedConversationId: sessionA)
        XCTAssertNil(values(metadata, workspaceA, panelA)[address])
        await store.returnHeldMailboxIdentity(surfaceId: panelA.uuidString)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain")
        XCTAssertEqual(values(metadata, workspaceA, panelA)["mailbox.delivery"] as? String, "stdin")
        let kept = await held(store)
        XCTAssertTrue(kept.isEmpty)
    }

    /// A verdict reached about a conversation whose agent is running takes
    /// nothing: its process is alive, or it has reported since the verdict
    /// (the operator resumed it by hand first).
    func testASkipTakesNothingFromAnAgentThatIsRunning() async throws {
        let (store, metadata) = try await seat()
        let previous = JournalOwnerRecovery.replaceProcessProbeForTesting { pid in
            pid == 4100 ? MailboxAgentForeground.ProcessTerminalInfo(
                processGroup: 4100, terminalForegroundGroup: 4100, terminalDevice: 1, isZombie: false, startTime: 1000) : nil
        }
        var taken = await store.holdMailboxIdentity(surfaceId: panelA.uuidString, skippedConversationId: sessionA)
        JournalOwnerRecovery.replaceProcessProbeForTesting(previous)
        XCTAssertTrue(taken.isEmpty, "its process is alive")
        // The report of 1_000 came after a verdict of 500.
        taken = await store.holdMailboxIdentity(surfaceId: panelA.uuidString, skippedConversationId: sessionA,
                                                decidedAt: Date(timeIntervalSince1970: 500))
        XCTAssertTrue(taken.isEmpty, "it reported after the verdict")
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain")
        taken = await store.holdMailboxIdentity(surfaceId: panelA.uuidString, skippedConversationId: sessionA,
                                                decidedAt: Date(timeIntervalSince1970: 1_500))
        XCTAssertEqual(taken[address], "captain")
    }

    /// The ticket's case: the skipped session is resumed by hand in another
    /// panel and sets its address there. A fresh agent in the first panel
    /// gets nothing, and the first panel never takes the address back.
    func testAFreshAgentInASkippedPanelGetsNoneOfTheOldIdentity() async throws {
        let (store, metadata) = try await seat()
        await store.holdMailboxIdentity(surfaceId: panelA.uuidString, skippedConversationId: sessionA)
        _ = try set(metadata, workspaceA, panelB, [address: "captain"])
        await report(store, sessionB, agent: secondAgent, at: 3_000)
        XCTAssertNil(values(metadata, workspaceA, panelA)[address])
        XCTAssertNil(values(metadata, workspaceA, panelA)["mailbox.delivery"])
        XCTAssertEqual(values(metadata, workspaceA, panelB)[address] as? String, "captain")
    }

    /// The held conversation returns after another panel of its workspace
    /// claimed its address: the newer claim keeps the address, the rest
    /// goes back.
    func testAReturningConversationDoesNotTakeAnAddressClaimedSince() async throws {
        let (store, metadata) = try await seat()
        await store.holdMailboxIdentity(surfaceId: panelA.uuidString, skippedConversationId: sessionA)
        _ = try set(metadata, workspaceA, panelB, [address: "captain"])
        _ = try set(metadata, workspaceA, panelA, ["mailbox.delivery": "silent"])
        await report(store, sessionA, agent: secondAgent, at: 3_000)
        let back = values(metadata, workspaceA, panelA)
        XCTAssertNil(back[address])
        XCTAssertEqual(back["mailbox.delivery"] as? String, "silent", "a key set since stays as set")
        XCTAssertEqual(back["mailbox.role"] as? String, "lead")
        XCTAssertEqual(values(metadata, workspaceA, panelB)[address] as? String, "captain")
    }

    /// A skip decided for a conversation the panel no longer holds touches
    /// nothing: the keys there now are the agent's that started since.
    func testASkipForAConversationThePanelNoLongerHoldsTakesNothing() async throws {
        let (store, metadata) = try await seat(conversation: sessionB)
        let taken = await store.holdMailboxIdentity(surfaceId: panelA.uuidString, skippedConversationId: sessionA)
        XCTAssertTrue(taken.isEmpty)
        let unnamed = await store.holdMailboxIdentity(surfaceId: panelA.uuidString, skippedConversationId: nil)
        XCTAssertTrue(unnamed.isEmpty)
        XCTAssertEqual(values(metadata, workspaceA, panelA)[address] as? String, "captain")
    }

    /// A panel with no conversation at all (a plain shell, an agent c11 does
    /// not track) whose terminal ended: nothing there answers, so the keys go.
    func testASkipOnAPanelWithNoConversationClearsItsMailboxIdentity() async throws {
        let metadata = PanelMetadataStore()
        let store = ConversationStore()
        await store.setIdentityMetadataForTesting(metadata)
        _ = try set(metadata, workspaceA, panelA, [address: "watcher", "mailbox.delivery": "stdin"])
        await store.holdMailboxIdentity(surfaceId: panelA.uuidString, skippedConversationId: nil)
        XCTAssertNil(values(metadata, workspaceA, panelA)[address])
        let none = await held(store)
        XCTAssertTrue(none.isEmpty)
    }

    /// Which settled host-end verdicts mean no agent is running the
    /// conversation in the panel. `kept` means one is.
    func testOnlyAVerdictThatLeavesNoAgentRunningGivesUpThePanelsIdentity() {
        typealias Phase = HCHostEndStatus.Phase
        for phase in [Phase.notResumed(reason: "x"), .failed(reason: "x"), .interrupted(reason: "x"), .noConversation] {
            XCTAssertTrue(phase.leavesConversationNotRunning, "\(phase)")
        }
        for phase in [Phase.deciding, .queued, .starting, .resuming, .resumed, .kept(reason: "x")] {
            XCTAssertFalse(phase.leavesConversationNotRunning, "\(phase)")
        }
    }

    /// What is held is saved with the panel's conversations, an older
    /// snapshot without it still loads, and a panel keeps a bounded number.
    func testHeldIdentityIsSavedWithThePanelAndOlderSnapshotsStillLoad() throws {
        var ref = ConversationRef(kind: "claude-code", id: sessionA, capturedVia: .hook, state: .suspended)
        ref.agentRun = firstAgent
        ref.transcriptPath = "/Users/test/.claude/projects/-Users-test-proj/\(sessionA).jsonl"
        var record = PanelConversations(active: ref, history: [])
        record.hold([address: "captain"], kind: "claude-code", id: sessionA)
        record.hold(["mailbox.role": "lead"], kind: "claude-code", id: sessionA.uppercased())
        XCTAssertEqual(record.heldMailboxIdentities?.count, 1)
        XCTAssertEqual(record.heldMailboxIdentities?.first?.keys, [address: "captain", "mailbox.role": "lead"])
        let data = try JSONEncoder().encode(record)
        XCTAssertEqual(try JSONDecoder().decode(PanelConversations.self, from: data), record)
        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        older.removeValue(forKey: "heldMailboxIdentities")
        var olderActive = try XCTUnwrap(older["active"] as? [String: Any])
        olderActive.removeValue(forKey: "transcriptPath")
        olderActive.removeValue(forKey: "agentRun")
        older["active"] = olderActive
        let loaded = try JSONDecoder().decode(PanelConversations.self, from: JSONSerialization.data(withJSONObject: older))
        XCTAssertNil(loaded.heldMailboxIdentities)
        XCTAssertEqual(loaded.active?.id, sessionA)
        XCTAssertNil(loaded.active?.agentRun)
        for index in 0..<(PanelConversations.heldIdentityLimit + 3) {
            record.hold([address: "seat-\(index)"], kind: "claude-code", id: "session-\(index)")
        }
        XCTAssertEqual(record.heldMailboxIdentities?.count, PanelConversations.heldIdentityLimit)
        XCTAssertEqual(record.heldMailboxIdentities?.last?.keys[address], "seat-\(PanelConversations.heldIdentityLimit + 2)")
    }
}
