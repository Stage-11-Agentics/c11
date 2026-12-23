import CryptoKit
import Foundation
import WebKit

/// C11-754: a browser panel only the operator drives, opened by a panel for
/// itself (`c11 browser open --operator-only`): dsh's web page, where the
/// operator answers approvals. No browser verb reads or acts on its page, from
/// any caller. Each owner has at most one; it closes when its owner closes.
struct OperatorOnlyBrowser: Codable, Hashable, Sendable {
    /// The panel that opened it, as c11 verified the caller.
    let owner: UUID
    /// The server it signs in to, as `http://127.0.0.1:5151`.
    let origin: String

    static let errorCode = "operator_only"

    /// The sign-in has a store of its own, per owner and per server. In a
    /// browser profile every agent's browser panel would share it. Cookies
    /// ignore the port, so in one store for all operator-only panels, or for
    /// all servers of one owner, any agent's own server on this Mac would be
    /// sent the sign-ins of the others.
    var storeIdentifier: UUID {
        var bytes = Array(SHA256.hash(data: Data("c11.operator-only|\(owner.uuidString)|\(origin)".utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0f | 0x80
        bytes[8] = bytes[8] & 0x3f | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    @MainActor private static var stores: [OperatorOnlyBrowser: WKWebsiteDataStore] = [:]

    @MainActor var dataStore: WKWebsiteDataStore {
        if let store = Self.stores[self] { return store }
        let store = WKWebsiteDataStore(forIdentifier: storeIdentifier)
        Self.stores[self] = store
        Self.record { $0.insert(storeIdentifier.uuidString) }
        return store
    }

    /// Every store on disk, so one left by a crash or by a session that was
    /// not restored can be removed: it still holds a sign-in.
    static let recordKey = "operatorOnlyBrowserStores"

    @MainActor private static func record(_ change: (inout Set<String>) -> Void) {
        let old = Set(UserDefaults.standard.stringArray(forKey: recordKey) ?? [])
        var new = old
        change(&new)
        if new != old { UserDefaults.standard.set(new.sorted(), forKey: recordKey) }
    }

    @MainActor private static func remove(_ identifier: UUID) {
        guard !stores.keys.contains(where: { $0.storeIdentifier == identifier }) else { return }
        WKWebsiteDataStore.remove(forIdentifier: identifier) { error in
            guard error == nil else { return } // still in use; a later open tries again
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard !stores.keys.contains(where: { $0.storeIdentifier == identifier }) else { return }
                    record { $0.remove(identifier.uuidString) }
                }
            }
        }
    }

    /// Removes the stores no panel uses, but not that of the page about to
    /// open. Run when a page is opened, by when a launch has restored its panels.
    @MainActor static func removeStrayStores(opening next: OperatorOnlyBrowser) {
        (UserDefaults.standard.stringArray(forKey: recordKey) ?? []).compactMap(UUID.init)
            .filter { $0 != next.storeIdentifier }.forEach(remove)
    }

    /// The panel is closed, or signs in to another server now.
    @MainActor func discardStore() {
        let identifier = storeIdentifier
        let store = dataStore
        Self.stores[self] = nil
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {
            // The emptied folder can go once nothing uses the store.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                MainActor.assumeIsolated { Self.remove(identifier) }
            }
        }
    }

    static var refusalMessage: String {
        String(localized: "browser.operatorOnly.refused",
               defaultValue: "This panel is for the operator only. An agent cannot read or drive it.")
    }
}

/// C11-761: the program that opened an owner's page keeps it to itself. It
/// hands c11 a random handle, and while it lives no other caller may re-point
/// or close the page, or set its storage: an agent's own shell runs in the
/// same terminal, so c11's proof of the calling panel does not tell them apart.
struct OperatorOnlyHold: Codable, Equatable, Sendable {
    /// SHA-256 of the handle. c11 never keeps the handle itself.
    let digest: String
    let holder: Holder

    struct Holder: Codable, Equatable, Sendable {
        /// The process whose child handed the handle over.
        let process: HCProcessIdentity
        /// It was the program the terminal's keyboard belongs to. Only such a
        /// program takes over a live hold, and only from one that was not.
        let foreground: Bool
    }

    static let handlePattern = "^[A-Za-z0-9_-]{32,128}$"

    init?(handle: String, holder: Holder) {
        guard handle.range(of: Self.handlePattern, options: .regularExpression) != nil else { return nil }
        self.digest = SHA256.hash(data: Data(handle.utf8)).map { String(format: "%02x", $0) }.joined()
        self.holder = holder
    }

    /// The caller's parent: the caller itself is a `c11` command that is gone
    /// a moment later.
    static func holder(for caller: HCVerifiedTerminal) -> Holder? {
        guard let peer = HCLocalProcess.read(caller.peerIdentity.pid), peer.identity == caller.peerIdentity,
              let parent = HCLocalProcess.read(peer.parentPID) else { return nil }
        let (own, root) = (terminal(of: parent.identity.pid), terminal(of: caller.rootIdentity.pid))
        // The same terminal: a program can lead a pseudo-terminal it made itself.
        let foreground = own != nil && own?.device == root?.device && own?.foregroundGroup == parent.identity.pid
        return Holder(process: parent.identity, foreground: foreground)
    }

    private static func terminal(of pid: Int32) -> (device: Int32, foregroundGroup: Int32)? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride,
              info.kp_proc.p_pid == pid, info.kp_eproc.e_tdev != -1 else { return nil }
        return (info.kp_eproc.e_tdev, info.kp_eproc.e_tpgid)
    }

    static let errorCode = "operator_only_held"

    static var refusalMessage: String {
        String(localized: "browser.operatorOnly.held",
               defaultValue: "Only the operator, or the program that opened this page, can change or close it.")
    }
}

/// Which panels are operator-only and whose they are, readable from any thread.
final class OperatorOnlyBrowsers: @unchecked Sendable {
    static let shared = OperatorOnlyBrowsers()

    private let lock = NSLock()
    private var entries: [UUID: OperatorOnlyBrowser] = [:]
    private var holds: [UUID: OperatorOnlyHold]
    private let defaults: UserDefaults
    private let isAlive: @Sendable (HCProcessIdentity) -> Bool

    /// Holds by owner. They outlive c11, as the programs that have them do.
    static let holdsKey = "operatorOnlyBrowserHolds"

    init(defaults: UserDefaults = .standard,
         isAlive: @escaping @Sendable (HCProcessIdentity) -> Bool = { HCLocalProcess.read($0.pid)?.identity == $0 }) {
        self.defaults = defaults
        self.isAlive = isAlive
        holds = defaults.data(forKey: Self.holdsKey).flatMap { try? JSONDecoder().decode([UUID: OperatorOnlyHold].self, from: $0) } ?? [:]
    }

    /// Whether a caller proven to come from `owner` may open, re-point or close
    /// its page. A handle where no live program holds one takes the hold, page
    /// or no page, so that a program has it before its agent runs a command.
    @MainActor func admits(owner: UUID, hold asked: OperatorOnlyHold?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let hold = holds[owner], isAlive(hold.holder.process) {
            guard let asked else { return false }
            if asked.digest == hold.digest { return true }
            guard asked.holder.foreground, !hold.holder.foreground else { return false }
        }
        guard let asked else { return true }
        holds[owner] = asked
        saveHolds()
        return true
    }

    /// The page a close of `panels` would take from a program that holds it.
    /// One that goes with its owner is no such page: that ends the program too.
    func held(closing panels: Set<UUID>) -> UUID? {
        lock.lock(); defer { lock.unlock() }
        return panels.first { panel in
            guard let owner = entries[panel]?.owner, !panels.contains(owner), let hold = holds[owner] else { return false }
            return isAlive(hold.holder.process)
        }
    }

    private func saveHolds() {
        holds = holds.filter { isAlive($0.value.holder.process) }
        defaults.set(try? JSONEncoder().encode(holds), forKey: Self.holdsKey)
    }

    private var installedCloseObserver = false

    func contains(_ panel: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[panel] != nil
    }

    func panels(of owner: UUID) -> [UUID] {
        lock.lock(); defer { lock.unlock() }
        return entries.filter { $0.value.owner == owner }.map(\.key)
    }

    @MainActor func register(_ panel: UUID, _ identity: OperatorOnlyBrowser) {
        if !installedCloseObserver {
            installedCloseObserver = true
            PanelLineage.shared.addPanelClosedForGoodObserver { [weak self] ids in
                guard let left = self?.closed(ids) else { return }
                left.stores.forEach { $0.discardStore() }
                guard !left.panels.isEmpty else { return }
                // After the close that is still running.
                DispatchQueue.main.async { MainActor.assumeIsolated { left.panels.forEach(Self.close) } }
            }
        }
        lock.lock(); entries[panel] = identity; lock.unlock()
    }

    /// Forgets the closed panels. Returns their stores, and the panels their
    /// owners leave behind.
    func closed(_ ids: Set<UUID>) -> (stores: [OperatorOnlyBrowser], panels: [UUID]) {
        lock.lock(); defer { lock.unlock() }
        let stores = ids.compactMap { entries.removeValue(forKey: $0) }
        if ids.reduce(false, { holds.removeValue(forKey: $1) != nil || $0 }) { saveHolds() }
        return (stores, entries.filter { ids.contains($0.value.owner) }.map(\.key))
    }

    @MainActor static func close(_ panel: UUID) {
        guard let place = AppDelegate.shared?.workspaceContainingPanel(panelId: panel) else { return }
        // Closing a workspace's last panel leaves a new shell in its place. Close the workspace
        // instead, unless that would move the operator to another one or drop one they pinned.
        if place.workspace.panels.count == 1, place.workspaceManager.workspaces.count > 1,
           place.workspaceManager.selectedWorkspaceId != place.workspace.id, !place.workspace.isPinned {
            place.workspaceManager.closeWorkspace(place.workspace)
        } else {
            _ = place.workspace.closePanel(panel, force: true)
        }
    }

    /// The owner's panel, where it is now.
    @MainActor func live(owner: UUID) -> (panel: BrowserPanel, workspace: Workspace, manager: WorkspaceManager)? {
        for id in panels(of: owner) {
            if let found = AppDelegate.shared?.workspaceContainingPanel(panelId: id),
               let panel = found.workspace.browserPanel(for: id) {
                return (panel, found.workspace, found.workspaceManager)
            }
        }
        return nil
    }
}

/// C11-754: an address that carries a secret in its query (a sign-in token).
/// c11 loads it, and shows, saves and logs it without the secret.
struct BrowserPrivateURL: Equatable, Sendable {
    let url: URL
    private let secrets: [String]

    /// Web addresses only: anything else would be handed to another app.
    init?(_ text: String) {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else { return nil }
        self.url = url
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = parts?.percentEncodedQuery ?? ""
        let fragment = parts?.percentEncodedFragment ?? ""
        let values = query.split(separator: "&").compactMap { item -> String? in
            item.split(separator: "=", maxSplits: 1).dropFirst().first.map(String.init)
        }
        // A short value (`v=1`) is no secret, and hiding it everywhere would mangle other text.
        let long = (values + [fragment, parts?.percentEncodedPassword ?? ""]).filter { $0.count >= 8 }
        secrets = long.isEmpty ? [query].filter { !$0.isEmpty } : long
    }

    /// Scheme, host and port.
    var origin: String { Self.origin(of: url) ?? "" }

    static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), var host = url.host?.lowercased() else { return nil }
        if host.contains(":"), !host.hasPrefix("[") { host = "[\(host)]" }
        // As the page's own `location.origin` has it, without a default port.
        let port = url.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    /// The address as c11 shows and saves it.
    var shown: URL { bare(url) }

    /// `url` itself, unless it holds the secret.
    func withholding(_ url: URL) -> URL {
        let text = url.absoluteString
        return secrets.contains { text.contains($0) } ? bare(url) : url
    }

    func withholding(_ text: String) -> String {
        secrets.reduce(text) { $0.replacingOccurrences(of: $1, with: "[withheld]") }
    }

    private func bare(_ url: URL) -> URL {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.query = nil
        parts?.fragment = nil
        parts?.user = nil
        parts?.password = nil
        return parts?.url ?? URL(string: "about:blank")!
    }
}

/// Every private address one panel has loaded: its history may still name an earlier one.
extension Array where Element == BrowserPrivateURL {
    func withholding(_ url: URL) -> URL { reduce(url) { $1.withholding($0) } }
    func withholding(_ text: String) -> String { reduce(text) { $1.withholding($0) } }
}

/// Puts values in a page's local storage before its first script runs, once:
/// a later reload keeps what the page has saved since.
enum BrowserLocalStorageSeed {
    static func script(_ values: [String: String], origins: [URL], stamp: Int) -> String? {
        let allowed = origins.compactMap(BrowserPrivateURL.origin)
        guard !values.isEmpty, let data = try? JSONSerialization.data(withJSONObject: ["values": values, "origins": allowed]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        // Every earlier seed is still installed, and runs first; the stamp keeps it from answering again.
        return """
        (() => { try {
          const seed = \(json);
          if (!seed.origins.includes(location.origin)) return;
          if (Number(sessionStorage.getItem('c11.seed') || 0) >= \(stamp)) return;
          sessionStorage.setItem('c11.seed', '\(stamp)');
          for (const [key, value] of Object.entries(seed.values)) localStorage.setItem(key, value);
        } catch (_) {} })();
        """
    }
}

/// Cookies ignore the port, so whatever an operator-only page loads from its
/// own host on another port is sent the sign-in, and any agent can listen on
/// one and put its address in a reply the page shows. This content rule list
/// blocks that host, in every frame, popup, fetch and WebSocket, except the
/// page's own server.
enum OperatorOnlyHostBlock {
    static let identifier = "c11-operator-only-host-block-1"

    static func ruleListJSON(origin: String) -> String? {
        guard let url = URL(string: origin), let scheme = url.scheme, let normal = BrowserPrivateURL.origin(of: url),
              let data = try? JSONSerialization.data(withJSONObject: rules(scheme: scheme, authority: String(normal.dropFirst(scheme.count + 3))))
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func rules(scheme: String, authority: String) -> [[String: Any]] {
        func literal(_ text: String) -> String {
            text.map { $0 == "[" || $0 == "]" ? "\\\($0)" : $0 == "." ? "[.]" : String($0) }.joined()
        }
        let host = authority.replacingOccurrences(of: ":[0-9]+$", with: "", options: .regularExpression)
        let userinfo = "([^/?#@]*@)?"
        // WebKit's url-filter has no alternation.
        let blocked = ["https?", "wss?"].map { "^\($0)://\(userinfo)\(literal(host))[:/?#]" }
        let own = [scheme, scheme == "https" ? "wss" : "ws"].map { "^\($0)://\(userinfo)\(literal(authority))[/?#]" }
        return blocked.map { ["trigger": ["url-filter": $0], "action": ["type": "block"]] }
            + own.map { ["trigger": ["url-filter": $0], "action": ["type": "ignore-previous-rules"]] }
            // WebKit also asks the rules about `window.open`, where a refusal is silent: a click on a link
            // to a local server would do nothing. c11 opens it in an ordinary panel; the load stays blocked.
            + [["trigger": ["url-filter": ".*", "resource-type": ["popup"]], "action": ["type": "ignore-previous-rules"]]]
    }

    /// Adds the list for `origin`. `false`: it could not be built, and the page must not load.
    @MainActor static func install(origin: String, into controller: WKUserContentController,
                                   completion: @escaping @MainActor (Bool) -> Void) {
        guard let json = ruleListJSON(origin: origin), let store = WKContentRuleListStore.default() else { completion(false); return }
        // One identifier for every server: the store on disk keeps only the last, and each page holds its own.
        store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: json) { list, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let list { controller.add(list) }
                    completion(list != nil)
                }
            }
        }
    }
}
