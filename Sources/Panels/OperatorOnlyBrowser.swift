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
        return store
    }

    /// The panel is closed, or signs in to another server now.
    @MainActor func discardStore() {
        let identifier = storeIdentifier
        let store = dataStore
        Self.stores[self] = nil
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {
            // The emptied folder can go once nothing uses the store.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                MainActor.assumeIsolated { WKWebsiteDataStore.remove(forIdentifier: identifier) { _ in } }
            }
        }
    }

    static var refusalMessage: String {
        String(localized: "browser.operatorOnly.refused",
               defaultValue: "This panel is for the operator only. An agent cannot read or drive it.")
    }
}

/// Which panels are operator-only and whose they are, readable from any thread.
final class OperatorOnlyBrowsers: @unchecked Sendable {
    static let shared = OperatorOnlyBrowsers()

    private let lock = NSLock()
    private var entries: [UUID: OperatorOnlyBrowser] = [:]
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
        return (stores, entries.filter { ids.contains($0.value.owner) }.map(\.key))
    }

    @MainActor static func close(_ panel: UUID) {
        _ = AppDelegate.shared?.workspaceContainingPanel(panelId: panel)?.workspace.closePanel(panel, force: true)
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
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        return "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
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
