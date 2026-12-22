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

    // Cookies ignore the port: an address an agent puts in a reply would carry the sign-in to its own server.
    func testThePageSendsItsSignInToNoOtherPort() async throws {
        let (home, thief) = (try Server(), try Server())
        defer { home.stop(); thief.stop() }
        let (to, port) = (thief.origin, thief.origin.split(separator: ":").last!)
        thief.bounce = "\(to)/bounced"
        home.body = """
        <title>page</title><img src="/own.png"><img src="\(to)/img"><iframe src="\(to)/frame"></iframe>
        <img src="http://localhost:\(port)/bounce"><script>
        fetch('\(to)/fetch', { mode: 'no-cors', credentials: 'include' }).catch(() => {});
        new WebSocket('ws://127.0.0.1:\(port)/socket'); new WebSocket(`ws://${location.host}/own-socket`);
        </script>
        """
        let all: Set = ["/img", "/frame", "/fetch", "/socket", "/bounced"]

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let plain = WKWebView(frame: .zero, configuration: configuration)
        plain.load(URLRequest(url: try XCTUnwrap(URL(string: "\(home.origin)/?control=1"))))
        for _ in 0..<500 where !all.isSubset(of: thief.paths) { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(all.isSubset(of: thief.paths), "control: without the block every route is open, \(thief.paths)")
        XCTAssertEqual(thief.requests.first { $0.path == "/img" }?.cookie, "sid=home", "control: and carries the sign-in")
        plain.stopLoading()
        home.forget(); thief.forget()

        let panel = BrowserPanel(workspaceId: UUID(), operatorOnly: OperatorOnlyBrowser(owner: UUID(), origin: home.origin))
        defer { panel.close(); OperatorOnlyBrowsers.shared.closed([panel.id]).stores.forEach { $0.discardStore() } }
        defer { _ = BrowserHistoryStore.shared.removeHistoryEntry(urlString: "\(home.origin)/") }
        panel.loadPrivately(try XCTUnwrap(BrowserPrivateURL("\(home.origin)/?token=\(UUID().uuidString)")))
        for _ in 0..<500 where !home.paths.isSuperset(of: ["/own.png", "/own-socket"]) || !thief.paths.contains("/bounce") {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(home.requests.first { $0.path == "/own.png" }?.cookie, "sid=home", "its own server is not blocked")
        XCTAssertTrue(home.paths.contains("/own-socket"))
        // What the operator types or downloads from another server gets a panel of its own.
        var elsewhere: [URL] = []
        panel.newPanelOpenedForTesting = { url, _ in elsewhere.append(url) }
        let other = try XCTUnwrap(URL(string: "\(to)/typed"))
        panel.navigate(to: other, recordTypedNavigation: true)
        XCTAssertTrue(panel.opensDownloadElsewhere(other))
        XCTAssertFalse(panel.opensDownloadElsewhere(try XCTUnwrap(URL(string: "\(home.origin)/file"))))
        XCTAssertEqual(elsewhere, [other, other])
        // So does a link the operator clicks: dsh's page opens those with `window.open`.
        panel.pageIsOnScreen = { _ in true }
        (panel.webView as? CmuxWebView)?.onOperatorInput?()
        _ = try? await panel.webView.evaluateJavaScript("window.open('\(to)/clicked', '_blank', 'noopener,noreferrer'); 1")
        for _ in 0..<300 where elsewhere.count < 3 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(elsewhere.last?.path, "/clicked", "a clicked link opens, and in an ordinary panel")
        _ = try? await panel.webView.evaluateJavaScript("location.href = '\(to)/page'; 1")
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(thief.paths, ["/bounce"], "only the request to another host name, which has no sign-in")
        XCTAssertNil(thief.requests.first?.cookie)
        XCTAssertEqual(panel.webView.url.flatMap(BrowserPrivateURL.origin), home.origin)
    }

    func testNothingLoadsBeforeTheBlockIsIn() {
        var gate = BrowserLoadGate<String>()
        var state = BrowserLoadGate<String>.State(operatorOnly: true)
        XCTAssertNil(gate.admit("page", in: state))
        XCTAssertEqual(gate.heldFor, .operatorOnlyBlock)
        XCTAssertNil(gate.resume(in: state))
        state.operatorOnlyBlockReady = true
        XCTAssertEqual(gate.resume(in: state), "page")
    }

    func testAnOriginIsWrittenAsThePageWritesIt() {
        for (address, origin) in ["http://127.0.0.1:80/?t=1": "http://127.0.0.1", "https://A.test:443/": "https://a.test",
                                  "https://a.test:80/": "https://a.test:80", "http://[::1]:5151/x": "http://[::1]:5151"] {
            XCTAssertEqual(URL(string: address).flatMap(BrowserPrivateURL.origin), origin)
        }
    }

    // A crash, or a session that was not restored, leaves a store that still holds a sign-in.
    func testAStoreNoPanelUsesIsRemoved() async throws {
        let (stray, live, next) = (UUID(), identity(), identity())
        autoreleasepool { _ = WKWebsiteDataStore(forIdentifier: stray) }
        _ = live.dataStore
        defer { live.discardStore() }
        let recorded = { Set(UserDefaults.standard.stringArray(forKey: OperatorOnlyBrowser.recordKey) ?? []) }
        XCTAssertTrue(recorded().contains(live.storeIdentifier.uuidString))
        UserDefaults.standard.set(Array(recorded().union([stray, next.storeIdentifier].map(\.uuidString))), forKey: OperatorOnlyBrowser.recordKey)
        for _ in 0..<100 where recorded().contains(stray.uuidString) {
            OperatorOnlyBrowser.removeStrayStores(opening: next)
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(recorded().contains(stray.uuidString))
        XCTAssertTrue(recorded().contains(next.storeIdentifier.uuidString), "the page about to open keeps its own")
        next.discardStore()
        XCTAssertTrue(recorded().contains(live.storeIdentifier.uuidString))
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
        private var html = "<title>page</title>hello"
        private var location: String?
        private func locked<T>(_ work: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return work() }
        var requests: [(path: String, cookie: String?)] { locked { asked } }
        var pages: [(path: String, cookie: String?)] { requests.filter { $0.path.hasPrefix("/?") } }
        var paths: Set<String> { Set(requests.map(\.path)).subtracting(["/favicon.ico"]) }
        var body: String { get { locked { html } } set { locked { html = newValue } } }
        /// Where `/bounce` redirects to.
        var bounce: String? { get { locked { location } } set { locked { location = newValue } } }
        func forget() { locked { asked = [] } }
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
                    let path = lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? ""
                    let body = path.hasPrefix("/?") ? self?.body ?? "" : ""
                    let status = path == "/bounce" ? "302 Found\r\nLocation: \(self?.bounce ?? "/")" : "200 OK"
                    let head = "HTTP/1.1 \(status)\r\nContent-Type: text/html\r\nSet-Cookie: sid=home; HttpOnly; SameSite=Strict; Path=/; Max-Age=600\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                    connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in connection.cancel() })
                }
            }
            listener.start(queue: .global())
            guard ready.wait(timeout: .now() + 5) == .success else { throw URLError(.cannotConnectToHost) }
        }

        func stop() { listener.cancel() }
    }
}
