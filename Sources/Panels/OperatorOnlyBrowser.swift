import Foundation
import WebKit

/// C11-754: a browser panel only the operator drives, opened by a panel for
/// itself (`c11 browser open --operator-only`): dsh's web page, where the
/// operator answers approvals. No browser verb acts on it, from any caller.
/// Each owner has at most one; it closes when its owner closes.
struct OperatorOnlyBrowser: Equatable, Sendable {
    /// The panel that opened it, as c11 verified the caller.
    let owner: UUID

    static let errorCode = "operator_only"

    /// Sign-ins here stay out of the operator's browser profiles. An ordinary
    /// browser panel, which any agent can open and drive, would otherwise be
    /// signed in on the same address.
    static func storeIdentifier(remoteWorkspace: UUID?) -> UUID {
        let shared = UUID(uuidString: "C1175400-0F0E-4B8A-9C11-09E2A7020001")!
        guard let remoteWorkspace else { return shared }
        // A c11 ssh workspace reaches its machine through a proxy set on the store, so it needs its own.
        let (a, b) = (shared.uuid, remoteWorkspace.uuid)
        return UUID(uuid: (a.0 ^ b.0, a.1 ^ b.1, a.2 ^ b.2, a.3 ^ b.3, a.4 ^ b.4, a.5 ^ b.5, a.6 ^ b.6, a.7 ^ b.7,
                           a.8 ^ b.8, a.9 ^ b.9, a.10 ^ b.10, a.11 ^ b.11, a.12 ^ b.12, a.13 ^ b.13, a.14 ^ b.14, a.15 ^ b.15))
    }

    @MainActor private static var stores: [UUID: WKWebsiteDataStore] = [:]

    @MainActor static func dataStore(remoteWorkspace: UUID?) -> WKWebsiteDataStore {
        let identifier = storeIdentifier(remoteWorkspace: remoteWorkspace)
        if let store = stores[identifier] { return store }
        let store = WKWebsiteDataStore(forIdentifier: identifier)
        stores[identifier] = store
        return store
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
    private var owners: [UUID: UUID] = [:]
    private var installedCloseObserver = false

    func contains(_ panel: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return owners[panel] != nil
    }

    func panels(of owner: UUID) -> [UUID] {
        lock.lock(); defer { lock.unlock() }
        return owners.filter { $0.value == owner }.map(\.key)
    }

    @MainActor func register(_ panel: UUID, owner: UUID) {
        if !installedCloseObserver {
            installedCloseObserver = true
            PanelLineage.shared.addPanelClosedForGoodObserver { [weak self] ids in
                guard let orphans = self?.closed(ids), !orphans.isEmpty else { return }
                // After the close that is still running.
                DispatchQueue.main.async { MainActor.assumeIsolated { orphans.forEach(Self.close) } }
            }
        }
        lock.lock(); owners[panel] = owner; lock.unlock()
    }

    /// Forgets the closed panels and returns the ones their owners leave behind.
    func closed(_ ids: Set<UUID>) -> [UUID] {
        lock.lock(); defer { lock.unlock() }
        for id in ids { owners[id] = nil }
        return owners.filter { ids.contains($0.value) }.map(\.key)
    }

    @MainActor private static func close(_ panel: UUID) {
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

/// Puts values in a page's local storage before its first script runs, once:
/// a later reload keeps what the page has saved since.
enum BrowserLocalStorageSeed {
    static func script(_ values: [String: String], origins: [URL], stamp: Int) -> String? {
        let allowed = origins.compactMap { url -> String? in
            guard let scheme = url.scheme, let host = url.host else { return nil }
            return "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
        }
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
