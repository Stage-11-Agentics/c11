import Foundation
import Combine

/// C11-397: live per-panel mail counts for the subtitle bar's mailbox cell.
///
/// No file watchers. The app already performs or records every change to a
/// panel's inbox: the dispatcher writes a delivery and turn-boundary drains
/// leave receipts. Each of those reports `inboxChanged`, which recounts that
/// panel with two directory listings on a utility queue. A doorbell ring does
/// not claim and does not report a change; the envelope is already unread
/// from the delivery. `recv --ack` or a confirmed inline delivery claims it and
/// the receipt recounts.
/// A reconcile recounts the panels whose cell is on screen every minute, and
/// every panel the store knows every five minutes, which catches hand-dropped
/// files.
///
/// Main-thread only, except `inboxChanged`, which any thread may call.
final class MailboxBadgeStore {
    static let shared = MailboxBadgeStore()

    static let reconcileInterval: TimeInterval = 60
    /// Every this many reconcile ticks, panels without a visible cell recount too.
    static let fullSweepEvery = 5

    private struct Key: Hashable {
        let workspaceId: UUID
        let panelId: UUID
    }

    private let queue = DispatchQueue(label: "com.stage11.c11.mailbox.badges", qos: .utility)
    private let mailboxesRoot: (UUID) -> URL?
    private let now: () -> Date

    private var summaries: [UUID: MailboxPanelMail.Summary] = [:]
    /// Messages a draft is holding. A file recount does not clear this.
    private var draftHolds: [UUID: Int] = [:]
    /// C11-712: messages that have waited past the ceiling on an agent c11 cannot tell is idle.
    private var turnUnknownHolds: [UUID: Int] = [:]
    /// C11-774: why each panel's waiting mail is not rung yet.
    private var waits: [UUID: MailboxHoldCopy.Wait] = [:]
    private var workspaceOfPanel: [UUID: UUID] = [:]
    private var models: [UUID: MailboxBadgeModel] = [:]
    private var owners: [UUID: WeakWorkspace] = [:]
    private var onScreen: [UUID: Int] = [:]
    private var pending: Set<Key> = []
    private var inFlight: Set<Key> = []
    private var reconcileTimer: Timer?
    private var reconcileTick = 0

    private struct WeakWorkspace {
        weak var value: Workspace?
    }

    init(
        mailboxesRoot: @escaping (UUID) -> URL? = { workspaceId in
            MailboxBadgeStore.stateURL.map {
                MailboxLayout.mailboxesRoot(state: $0, workspaceId: workspaceId)
            }
        },
        now: @escaping () -> Date = { Date() }
    ) {
        self.mailboxesRoot = mailboxesRoot
        self.now = now
    }

    /// Resolved once: the state root never moves while the app runs.
    private static let stateURL: URL? = try? MailboxLayout.defaultStateURL()

    // MARK: - Reads (main thread)

    /// Cached counts; a miss schedules a count and reads empty until it lands.
    /// Sidebar-hot through `Workspace.panelTitleBarState`, so no I/O here.
    @MainActor
    func summary(workspace: Workspace, panelId: UUID) -> MailboxPanelMail.Summary {
        guard !workspace.isRetiredForWindowClose else { return .empty }
        owners[panelId] = WeakWorkspace(value: workspace)
        track(panelId: panelId, workspaceId: workspace.id)
        return summaries[panelId] ?? .empty
    }

    /// A live panel's bar read it: count it now if it is new here or moved
    /// workspaces, and keep it on the reconcile from then on. Only this read
    /// starts tracking a panel; a change report never does.
    func track(panelId: UUID, workspaceId: UUID) {
        guard workspaceOfPanel[panelId] != workspaceId else { return }
        workspaceOfPanel[panelId] = workspaceId
        schedule(Key(workspaceId: workspaceId, panelId: panelId))
        startReconcileIfNeeded()
    }

    /// The panel is on the reconcile (a live panel the store knows).
    func isTracking(panelId: UUID) -> Bool {
        workspaceOfPanel[panelId] != nil
    }

    /// The last count that landed, without scheduling one.
    func cachedSummary(panelId: UUID) -> MailboxPanelMail.Summary {
        summaries[panelId] ?? .empty
    }

    /// Unlike the cell's empty placeholder, an unmeasured inbox is unknown.
    /// Does not start tracking, schedule a recount, or claim any mail.
    func knownSummary(panelId: UUID) -> MailboxPanelMail.Summary? {
        summaries[panelId]
    }

    /// The observable counts one mailbox cell renders.
    @MainActor
    func model(workspace: Workspace, panelId: UUID) -> MailboxBadgeModel {
        guard !workspace.isRetiredForWindowClose else {
            let model = MailboxBadgeModel(panelId: panelId)
            model.apply(.empty, now: now())
            return model
        }
        _ = summary(workspace: workspace, panelId: panelId)
        if let model = models[panelId] { return model }
        let model = makeModel(panelId: panelId)
        model.apply(summaries[panelId] ?? .empty, now: now())
        return model
    }

    /// The cell's model, including a draft hold recorded before the cell existed.
    /// Tests use this without a workspace. The bar goes through `model(workspace:panelId:)`.
    func modelForPanel(_ panelId: UUID) -> MailboxBadgeModel {
        models[panelId] ?? makeModel(panelId: panelId)
    }

    private func makeModel(panelId: UUID) -> MailboxBadgeModel {
        let model = MailboxBadgeModel(panelId: panelId)
        model.setDraftHold(draftHolds[panelId] ?? 0)
        model.setTurnUnknownHold(turnUnknownHolds[panelId] ?? 0)
        model.setWait(waits[panelId])
        models[panelId] = model
        return model
    }

    /// How many messages a draft is holding for this panel. Zero when it is not.
    func draftHoldCount(panelId: UUID) -> Int {
        draftHolds[panelId] ?? 0
    }

    /// Publish or clear the draft hold. Any thread. A recount that still has
    /// unread mail does not call this. A recount that finds the last unread
    /// message claimed does.
    func setDraftHold(panelId: UUID, count: Int) {
        let apply = { [weak self] in
            guard let self else { return }
            let next = max(0, count)
            let previous = self.draftHolds[panelId] ?? 0
            if next == previous { return }
            if next == 0 {
                self.draftHolds.removeValue(forKey: panelId)
            } else {
                self.draftHolds[panelId] = next
            }
            self.models[panelId]?.setDraftHold(next)
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    /// C11-712: how many messages the panel shows as waiting on an agent c11 cannot tell is idle.
    func turnUnknownHoldCount(panelId: UUID) -> Int {
        turnUnknownHolds[panelId] ?? 0
    }

    /// Publish or clear that line. Any thread.
    func setTurnUnknownHold(panelId: UUID, count: Int) {
        let apply = { [weak self] in
            guard let self else { return }
            let next = max(0, count)
            if next == (self.turnUnknownHolds[panelId] ?? 0) { return }
            if next == 0 {
                self.turnUnknownHolds.removeValue(forKey: panelId)
            } else {
                self.turnUnknownHolds[panelId] = next
            }
            self.models[panelId]?.setTurnUnknownHold(next)
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    /// Publish or clear why the panel's mail waits. Main thread, where the doorbell decides.
    func setWait(panelId: UUID, _ wait: MailboxHoldCopy.Wait?) {
        guard waits[panelId] != wait else { return }
        waits[panelId] = wait
        models[panelId]?.setWait(wait)
    }

    func inboxURL(workspaceId: UUID, panelId: UUID) -> URL? {
        mailboxesRoot(workspaceId).map { MailboxPanelMail.inboxURL(mailboxesRoot: $0, panelId: panelId) }
    }

    // MARK: - Visibility (main thread)

    /// A mailbox cell is on screen; keep its counts reconciled.
    func cellAppeared(panelId: UUID) {
        onScreen[panelId, default: 0] += 1
        if let workspaceId = workspaceOfPanel[panelId] {
            schedule(Key(workspaceId: workspaceId, panelId: panelId))
        }
        startReconcileIfNeeded()
    }

    func cellDisappeared(panelId: UUID) {
        guard let count = onScreen[panelId] else { return }
        if count <= 1 { onScreen.removeValue(forKey: panelId) } else { onScreen[panelId] = count - 1 }
    }

    /// A closed panel's counts and model go away with it.
    func forget(panelId: UUID) {
        summaries.removeValue(forKey: panelId)
        draftHolds.removeValue(forKey: panelId)
        turnUnknownHolds.removeValue(forKey: panelId)
        waits.removeValue(forKey: panelId)
        workspaceOfPanel.removeValue(forKey: panelId)
        models.removeValue(forKey: panelId)
        owners.removeValue(forKey: panelId)
        onScreen.removeValue(forKey: panelId)
        if workspaceOfPanel.isEmpty {
            reconcileTimer?.invalidate()
            reconcileTimer = nil
        }
    }

    // MARK: - Change reports (any thread)

    /// A panel's inbox changed. A nil panel means "some inbox in this
    /// workspace", for a drain that did not say whose mail it took.
    static func inboxChanged(workspaceId: UUID, panelId: UUID?) {
        let report = { MailboxBadgeStore.shared.inboxChanged(workspaceId: workspaceId, panelId: panelId) }
        if Thread.isMainThread { report() } else { DispatchQueue.main.async(execute: report) }
    }

    /// Main thread. Recounts only panels the store tracks: a delivery that
    /// lands after `forget` must not put the closed panel back on the sweep.
    /// A tracked panel reported from another workspace has moved there.
    func inboxChanged(workspaceId: UUID, panelId: UUID?) {
        if let panelId {
            guard workspaceOfPanel[panelId] != nil else { return }
            workspaceOfPanel[panelId] = workspaceId
            schedule(Key(workspaceId: workspaceId, panelId: panelId))
        } else {
            for (panel, workspace) in workspaceOfPanel where workspace == workspaceId {
                schedule(Key(workspaceId: workspace, panelId: panel))
            }
        }
    }

    // MARK: - Counting

    private func schedule(_ key: Key) {
        guard !inFlight.contains(key) else {
            pending.insert(key)
            return
        }
        inFlight.insert(key)
        guard let inbox = inboxURL(workspaceId: key.workspaceId, panelId: key.panelId) else {
            inFlight.remove(key)
            return
        }
        queue.async { [weak self] in
            let summary = autoreleasepool { MailboxPanelMail.summary(inbox: inbox) }
            DispatchQueue.main.async {
                self?.landed(summary, for: key)
            }
        }
    }

    private func landed(_ summary: MailboxPanelMail.Summary, for key: Key) {
        inFlight.remove(key)
        // The panel moved to another workspace while this count ran.
        if workspaceOfPanel[key.panelId] == key.workspaceId {
            let previous = summaries[key.panelId] ?? .empty
            summaries[key.panelId] = summary
            models[key.panelId]?.apply(summary, now: now())
            if previous.unread > 0, let cleared = MailboxHoldNotice.holdAfterReceipt(unread: summary.unread) {
                setDraftHold(panelId: key.panelId, count: cleared)
                setTurnUnknownHold(panelId: key.panelId, count: cleared)
                setWait(panelId: key.panelId, nil)
            }
            if previous.hasMail != summary.hasMail {
                // Mail can be what gives a panel its bar; the bar's presence is
                // read from the workspace, so the workspace republishes.
                owners[key.panelId]?.value?.objectWillChange.send()
            }
        }
        if pending.remove(key) != nil, workspaceOfPanel[key.panelId] == key.workspaceId { schedule(key) }
    }

    private func startReconcileIfNeeded() {
        guard reconcileTimer == nil, !workspaceOfPanel.isEmpty else { return }
        let timer = Timer(timeInterval: Self.reconcileInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.reconcileTick += 1
            let everyPanel = self.reconcileTick % Self.fullSweepEvery == 0
            for (panelId, workspaceId) in self.workspaceOfPanel where everyPanel || self.onScreen[panelId] != nil {
                self.schedule(Key(workspaceId: workspaceId, panelId: panelId))
            }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        reconcileTimer = timer
    }
}

/// One panel's counts as its mailbox cell and drawer observe them.
final class MailboxBadgeModel: ObservableObject {
    let panelId: UUID
    @Published private(set) var summary: MailboxPanelMail.Summary = .empty
    /// Unread messages the doorbell will not type because the composer holds a draft.
    @Published private(set) var heldBehindDraft = 0
    /// C11-712: unread messages that have waited past the ceiling on an agent c11 cannot tell is idle.
    @Published private(set) var heldTurnUnknown = 0
    /// C11-774: why the waiting mail is not rung yet; nil once it is, or with none waiting.
    @Published private(set) var wait: MailboxHoldCopy.Wait?
    /// The newest unread message landed within the last three minutes.
    @Published private(set) var isFresh = false
    /// Bumps on every recount that changed something, so an open drawer reloads.
    @Published private(set) var revision = 0

    private var freshTimer: Timer?

    init(panelId: UUID) {
        self.panelId = panelId
    }

    deinit {
        freshTimer?.invalidate()
    }

    func setDraftHold(_ count: Int) {
        let next = max(0, count)
        if next != heldBehindDraft { heldBehindDraft = next }
    }

    func setTurnUnknownHold(_ count: Int) {
        let next = max(0, count)
        if next != heldTurnUnknown { heldTurnUnknown = next }
    }

    func setWait(_ next: MailboxHoldCopy.Wait?) {
        if next != wait { wait = next }
    }

    func apply(_ summary: MailboxPanelMail.Summary, now: Date) {
        let hadUnread = self.summary.unread > 0
        if summary != self.summary {
            self.summary = summary
            revision &+= 1
        }
        // A first empty count is not a receipt. Clearing there would drop a
        // hold recorded before the cell had a summary. Unread falling to zero
        // is the claim.
        if hadUnread, let cleared = MailboxHoldNotice.holdAfterReceipt(unread: summary.unread) {
            setDraftHold(cleared)
            setTurnUnknownHold(cleared)
            setWait(nil)
        }
        let fresh = summary.isFresh(now: now)
        if fresh != isFresh { isFresh = fresh }
        freshTimer?.invalidate()
        freshTimer = nil
        if let until = summary.freshUntil(now: now) {
            let timer = Timer(fire: until.addingTimeInterval(0.5), interval: 0, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.apply(self.summary, now: Date())
            }
            RunLoop.main.add(timer, forMode: .common)
            freshTimer = timer
        }
    }
}
