import Network
import WebKit
import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

// C11-754: a browser panel only the operator drives, and an address whose
// secret c11 never shows, saves or logs.
@MainActor
final class OperatorOnlyBrowserTests: XCTestCase {
    private let token = "SECRETsecretSECRETsecretSECRETsecretSECRET1"
    private var address: BrowserPrivateURL { BrowserPrivateURL("http://127.0.0.1:5151/?token=\(token)\n")! }

    func testTheSecretIsWithheldFromEveryAddressThatHoldsIt() {
        XCTAssertEqual(address.url.query, "token=\(token)")
        XCTAssertEqual(address.shown.absoluteString, "http://127.0.0.1:5151/")
        for other in ["http://alias.localhost:5151/?token=\(token)", "http://127.0.0.1:5151/a?x=1&t=\(token)#top"] {
            XCTAssertFalse(address.withholding(URL(string: other)!).absoluteString.contains("SECRET"), other)
        }
        let plain = URL(string: "http://127.0.0.1:5151/session?tab=2#top")!
        XCTAssertEqual(address.withholding(plain), plain, "an address without the secret is left alone")
        XCTAssertEqual(address.withholding("kind=allow url=http://127.0.0.1:5151/?token=\(token)"),
                       "kind=allow url=http://127.0.0.1:5151/?token=[withheld]")
    }

    func testOnlyAWebAddressIsPrivate() {
        for text in ["", "file:///etc/hosts", "c11://panel/x", "javascript:alert(1)", "127.0.0.1:5151", "http://"] {
            XCTAssertNil(BrowserPrivateURL(text), text)
        }
        XCTAssertFalse(BrowserPrivateURL("https://user:hunter2hunter2@example.com/x")!.shown.absoluteString.contains("hunter2"))
    }

    func testNoBrowserVerbActsOnIt() {
        let panel = BrowserPanel(workspaceId: UUID(), operatorOnly: identity())
        defer { panel.close(); _ = OperatorOnlyBrowsers.shared.closed([panel.id]) }
        for method in ["browser.eval", "browser.click", "browser.navigate", "browser.snapshot", "browser.fill", "browser.screenshot",
                       "browser.cookies.get", "browser.state.save", "browser.storage.get", "browser.focus_webview", "browser.reload"] {
            for key in ["surface_id", "panel_id", "tab_id"] {
                guard case .err(let code, _, _)? = TerminalController.showViewerBrowserRefusal(method: method, params: [key: panel.id.uuidString]) else {
                    XCTFail("\(method) by \(key)"); continue
                }
                XCTAssertEqual(code, OperatorOnlyBrowser.errorCode)
            }
        }
        XCTAssertNil(TerminalController.showViewerBrowserRefusal(method: "browser.eval", params: ["surface_id": UUID().uuidString]))
        // The handlers' own check, for a short ref or the focused panel.
        guard case .err(OperatorOnlyBrowser.errorCode, _, _)? = TerminalController.automationRefusal(panel) else { return XCTFail("by panel") }
        XCTAssertNil(TerminalController.automationRefusal(BrowserPanel(workspaceId: UUID())))
    }

    func testAnOwnersCloseNamesOnlyItsOwnPanel() {
        let index = OperatorOnlyBrowsers()
        let (a, b, ofA, ofB) = (UUID(), UUID(), identity(), identity())
        index.register(a, ofA)
        index.register(b, ofB)
        XCTAssertEqual(index.panels(of: ofA.owner), [a])
        XCTAssertEqual(index.closed([ofA.owner]).panels, [a])
        XCTAssertEqual(index.closed([a]).stores, [ofA], "a closed panel's sign-in is given up")
        XCTAssertFalse(index.contains(a))
        XCTAssertEqual(index.panels(of: ofB.owner), [b])
        XCTAssertEqual(index.closed([b, ofB.owner]).panels, [], "closed together, nothing is left to close")
    }

    func testEverySignInHasAStoreOfItsOwn() {
        let one = identity()
        let others = [identity(), OperatorOnlyBrowser(owner: one.owner, origin: "http://127.0.0.1:9999")]
        XCTAssertEqual(one.storeIdentifier, OperatorOnlyBrowser(owner: one.owner, origin: one.origin).storeIdentifier)
        XCTAssertEqual(Set(([one] + others).map(\.storeIdentifier)).count, 3)
    }

    // A server that answers without a redirect leaves the token in WebKit's own address and history.
    func testTheTokenStaysOutAndTheCookieStaysHome() async throws {
        let (first, second) = (try Server(), try Server())
        // The history is the machine's own, kept between runs: tokens of this run only, and nothing left behind.
        let (token, later) = ("SECRET\(UUID().uuidString)", "LATER\(UUID().uuidString)")
        func visited() -> [String] {
            BrowserHistoryStore.shared.entries.map(\.url).filter { $0.hasPrefix(first.origin) || $0.hasPrefix(second.origin) }
        }
        defer { visited().forEach { _ = BrowserHistoryStore.shared.removeHistoryEntry(urlString: $0) } }
        defer { first.stop(); second.stop() }
        // In a remote workspace too, the page is this Mac's.
        let panel = BrowserPanel(workspaceId: UUID(), isRemoteWorkspace: true, operatorOnly: OperatorOnlyBrowser(owner: UUID(), origin: first.origin))
        let owner = try XCTUnwrap(panel.operatorOnly).owner
        defer { panel.close(); OperatorOnlyBrowsers.shared.closed([panel.id]).stores.forEach { $0.discardStore() } }
        XCTAssertTrue(panel.refusesAutomation)
        XCTAssertTrue(OperatorOnlyBrowsers.shared.contains(panel.id))

        func load(_ server: Server, _ token: String) async throws {
            let before = server.pages.count
            panel.loadPrivately(try XCTUnwrap(BrowserPrivateURL("\(server.origin)/?token=\(token)")))
            XCTAssertEqual(panel.currentURL?.absoluteString, "\(server.origin)/")
            for _ in 0..<500 where server.pages.count == before || panel.webView.isLoading { try await Task.sleep(nanoseconds: 10_000_000) }
            XCTAssertTrue(panel.webView.url?.absoluteString.contains(token) == true, "control: WebKit itself holds the token")
        }
        try await load(first, token)
        try await load(first, later)
        XCTAssertEqual(first.pages.map(\.cookie), [nil, "sid=home"], "the page stays signed in to its own server")
        XCTAssertTrue(panel.webView.backForwardList.backList.contains { $0.url.absoluteString.contains(token) }, "control")
        let seen = [panel.currentURL?.absoluteString ?? "", panel.preferredURLStringForOmnibar() ?? "", "\(panel.sessionNavigationHistorySnapshot())",
                    panel.displayTitle, "\(visited())"].joined(separator: " ")
        XCTAssertTrue(seen.contains(first.origin))
        XCTAssertFalse(seen.contains(token), seen)
        XCTAssertFalse(seen.contains(later), seen)

        let panelID = panel.id
        try await load(second, later)
        XCTAssertEqual(second.pages.map(\.cookie), [nil], "another server on this Mac is never sent the sign-in")
        XCTAssertEqual(panel.id, panelID)
        XCTAssertEqual(panel.operatorOnly, OperatorOnlyBrowser(owner: owner, origin: second.origin))
        XCTAssertEqual(OperatorOnlyBrowsers.shared.panels(of: owner), [panelID])
    }

    func testTheOwnerSurvivesASessionSnapshot() throws {
        var snapshot = SessionBrowserPanelSnapshot(urlString: "http://127.0.0.1:5151/", profileID: nil, shouldRenderWebView: true,
                                                   pageZoom: 1, developerToolsVisible: false, backHistoryURLStrings: nil, forwardHistoryURLStrings: nil)
        XCTAssertNil(try roundTrip(snapshot).operatorOnly)
        let whose = identity()
        snapshot.operatorOnly = whose
        XCTAssertEqual(try roundTrip(snapshot).operatorOnly, whose)
    }

    private func identity() -> OperatorOnlyBrowser { OperatorOnlyBrowser(owner: UUID(), origin: address.origin) }

    private func roundTrip(_ snapshot: SessionBrowserPanelSnapshot) throws -> SessionBrowserPanelSnapshot {
        try JSONDecoder().decode(SessionBrowserPanelSnapshot.self, from: JSONEncoder().encode(snapshot))
    }

    // The value is there before the page's first script, once: a reload keeps what the page saved.
    func testAStorageSeedAppliesOnceAndOnlyOnItsOrigin() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        func seed(_ value: String, stamp: Int) {
            let script = BrowserLocalStorageSeed.script(["k": value], origins: [URL(string: "http://seed.test:81/x?token=1")!], stamp: stamp)!
            configuration.userContentController.addUserScript(
                WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient))
        }
        func load(_ base: String, then script: String = "") async throws -> String {
            let done = Loaded()
            webView.navigationDelegate = done
            webView.loadHTMLString("<script>window.first = localStorage.getItem('k'); \(script)</script>", baseURL: URL(string: base)!)
            await fulfillment(of: [done.loaded], timeout: 10)
            return try await webView.evaluateJavaScript("String(window.first)") as? String ?? ""
        }
        seed("one", stamp: 1)
        var first = try await load("http://seed.test:81/", then: "localStorage.setItem('k', 'chosen')")
        XCTAssertEqual(first, "one")
        first = try await load("http://seed.test:81/")
        XCTAssertEqual(first, "chosen", "a reload keeps the page's own value")
        seed("two", stamp: 2)
        first = try await load("http://seed.test:81/")
        XCTAssertEqual(first, "two")
        first = try await load("http://seed.test:82/")
        XCTAssertEqual(first, "null", "another port is another site")
        XCTAssertNil(BrowserLocalStorageSeed.script([:], origins: [], stamp: 1))
    }

    private final class Loaded: NSObject, WKNavigationDelegate {
        let loaded = XCTestExpectation(description: "loaded")
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loaded.fulfill() }
    }

    /// Answers every page 200 with a cookie, and keeps what it was asked.
    private final class Server: @unchecked Sendable {
        private let listener: NWListener
        private let lock = NSLock()
        private var asked: [(path: String, cookie: String?)] = []
        var pages: [(path: String, cookie: String?)] { lock.lock(); defer { lock.unlock() }; return asked.filter { $0.path.hasPrefix("/?") } }
        var origin: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)" }

        init() throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
            listener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: .global())
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                    let lines = String(decoding: data ?? Data(), as: UTF8.self).components(separatedBy: "\r\n")
                    let cookie = lines.first { $0.lowercased().hasPrefix("cookie:") }.map { String($0.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
                    if let self {
                        self.lock.lock()
                        self.asked.append((lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? "", cookie))
                        self.lock.unlock()
                    }
                    let body = "<title>page</title>hello"
                    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nSet-Cookie: sid=home; HttpOnly; SameSite=Strict; Path=/; Max-Age=600\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
            listener.start(queue: .global())
            guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
        }

        func stop() { listener.cancel() }
    }
}
