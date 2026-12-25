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

// C11-761: while the program that opened the page lives, nobody else but the
// operator re-points it, closes it or sets its storage.
@MainActor
final class OperatorOnlyHoldTests: XCTestCase {
    private let (mine, other) = (String(repeating: "m", count: 43), String(repeating: "o", count: 43))
    private let program = HCProcessIdentity(pid: 700, startTimeMicroseconds: 1)
    private let second = HCProcessIdentity(pid: 701, startTimeMicroseconds: 2)

    private func hold(_ handle: String, _ process: HCProcessIdentity, foreground: Bool = true) -> OperatorOnlyHold {
        OperatorOnlyHold(handle: handle, holder: .init(process: process, foreground: foreground))!
    }

    private final class Alive: @unchecked Sendable { var pids: Set<Int32> = [700, 701] }

    private func withIndex(_ body: (OperatorOnlyBrowsers, Alive, () -> OperatorOnlyBrowsers) throws -> Void) rethrows {
        let suite = "OperatorOnlyHoldTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let alive = Alive()
        let make = { OperatorOnlyBrowsers(defaults: defaults, isAlive: { alive.pids.contains($0.pid) }) }
        try body(make(), alive, make)
        XCTAssertFalse("\(defaults.persistentDomain(forName: suite) ?? [:])".contains(mine))
        if let saved = defaults.data(forKey: OperatorOnlyBrowsers.holdsKey) {
            XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains(mine), "the handle itself is never saved")
        }
    }

    func testOnlyTheHandleIsAdmittedWhileItsProgramLives() {
        withIndex { index, alive, relaunched in
            let (owner, elsewhere) = (UUID(), UUID())
            XCTAssertTrue(index.admits(owner: owner, hold: nil), "nobody holds it")
            XCTAssertTrue(index.admits(owner: owner, hold: hold(mine, program)))
            XCTAssertFalse(index.admits(owner: owner, hold: nil))
            XCTAssertFalse(index.admits(owner: owner, hold: hold(other, second)))
            XCTAssertFalse(index.admits(owner: owner, hold: hold(other, program)), "a command the program itself ran for its agent")
            XCTAssertTrue(index.admits(owner: owner, hold: hold(mine, second)), "the handle is what counts")
            XCTAssertTrue(index.admits(owner: elsewhere, hold: nil), "another panel's page is its own")

            let after = relaunched()
            XCTAssertFalse(after.admits(owner: owner, hold: nil), "the program outlives c11, and so does its hold")
            XCTAssertTrue(after.admits(owner: owner, hold: hold(mine, program)))

            alive.pids = [701]
            XCTAssertTrue(after.admits(owner: owner, hold: nil), "a program that is gone holds nothing")
            XCTAssertTrue(after.admits(owner: owner, hold: hold(other, second)), "the restarted one takes over")
            XCTAssertFalse(after.admits(owner: owner, hold: hold(mine, program)))
        }
    }

    func testTheTerminalsOwnProgramTakesOverFromOneThatIsNot() {
        withIndex { index, _, _ in
            let owner = UUID()
            XCTAssertTrue(index.admits(owner: owner, hold: hold(other, second, foreground: false)))
            XCTAssertFalse(index.admits(owner: owner, hold: hold(mine, program, foreground: false)))
            XCTAssertTrue(index.admits(owner: owner, hold: hold(mine, program)))
            XCTAssertFalse(index.admits(owner: owner, hold: hold(other, second)), "but never from another such program")
        }
    }

    func testAReusedProcessNumberHoldsNothing() throws {
        let suite = "OperatorOnlyHoldTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let index = OperatorOnlyBrowsers(defaults: defaults), (living, reused) = (UUID(), UUID())
        let me = try XCTUnwrap(HCLocalProcess.read(getpid())?.identity)
        XCTAssertTrue(index.admits(owner: living, hold: hold(mine, me)))
        XCTAssertFalse(index.admits(owner: living, hold: nil))
        XCTAssertTrue(index.admits(owner: reused, hold: hold(mine, HCProcessIdentity(pid: me.pid, startTimeMicroseconds: 1))))
        XCTAssertTrue(index.admits(owner: reused, hold: nil))
    }

    func testAHandleIsLongAndPlain() {
        for bad in ["", "short", String(repeating: "a", count: 31), String(repeating: "a", count: 129), mine + "\n", mine + " x"] {
            XCTAssertNil(OperatorOnlyHold(handle: bad, holder: .init(process: program, foreground: true)), bad)
        }
    }

    func testOnlyACloseThatLeavesTheProgramRunningIsHeld() {
        withIndex { index, alive, _ in
            let (owner, page, free) = (UUID(), UUID(), UUID())
            index.register(page, OperatorOnlyBrowser(owner: owner, origin: "http://127.0.0.1:1"))
            index.register(free, OperatorOnlyBrowser(owner: UUID(), origin: "http://127.0.0.1:2"))
            XCTAssertNil(index.held(closing: [page]))
            XCTAssertTrue(index.admits(owner: owner, hold: hold(mine, program)))
            XCTAssertEqual(index.held(closing: [UUID(), page, free]), page)
            XCTAssertNil(index.held(closing: [page, owner]), "its owner's close takes it along")
            XCTAssertNil(index.held(closing: [free, UUID()]))
            alive.pids = []
            XCTAssertNil(index.held(closing: [page]), "a dead program leaves nothing stuck")
        }
    }

    /// A shell that leads a terminal of its own, its background job, and that job's child.
    /// None of them writes to that terminal: a session leader's exit waits, SIGKILL or not, until
    /// its terminal's output is read, and nobody reads this one (C11-776).
    func testTheHolderIsTheCallersParentAndKnowsWhetherItLeadsTheTerminal() throws {
        var (primary, replica): (Int32, Int32) = (-1, -1)
        var name = [CChar](repeating: 0, count: 128)
        XCTAssertEqual(openpty(&primary, &replica, &name, nil, nil), 0)
        defer { close(primary); close(replica) }
        var (actions, attributes): (posix_spawn_file_actions_t?, posix_spawnattr_t?)
        posix_spawn_file_actions_init(&actions); posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawn_file_actions_addopen(&actions, 0, name, O_RDWR, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0); posix_spawn_file_actions_adddup2(&actions, 1, 2)
        var shell: pid_t = 0
        let words: [String] = ["/bin/sh", "-c", "/bin/sh -c '/bin/sleep 30; :' & wait"]
        let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        guard posix_spawn(&shell, "/bin/sh", &actions, &attributes, argv, nil) == 0 else { return XCTFail("no shell") }
        defer {
            kill(-shell, SIGKILL)
            var (status, tries): (Int32, Int) = (0, 0)
            while waitpid(shell, &status, WNOHANG) == 0, tries < 500 { usleep(10_000); tries += 1 }
            XCTAssertLessThan(tries, 500, "the killed shell never exited")
        }
        func child(of pid: pid_t) throws -> pid_t {
            for _ in 0..<500 {
                var found: [pid_t] = [0, 0]
                if proc_listchildpids(pid, &found, 8) > 0, found[0] > 0 { return found[0] }
                usleep(10_000)
            }
            throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "the shell started nothing"])
        }
        let job = try child(of: shell), sleeper = try child(of: job)
        func identity(_ pid: pid_t) throws -> HCProcessIdentity { try XCTUnwrap(HCLocalProcess.read(pid)?.identity) }
        func holder(_ peer: pid_t, root: pid_t? = nil) throws -> OperatorOnlyHold.Holder? {
            OperatorOnlyHold.holder(for: HCVerifiedTerminal(key: HCTerminalKey(owningCoreID: "own", localAddress: "t1"),
                                                            rootIdentity: try identity(root ?? shell), peerIdentity: try identity(peer)))
        }
        XCTAssertEqual(try holder(job), .init(process: try identity(shell), foreground: true))
        XCTAssertEqual(try holder(sleeper), .init(process: try identity(job), foreground: false))
        XCTAssertEqual(try holder(job, root: getpid()), .init(process: try identity(shell), foreground: false), "it leads a terminal it made itself")
    }

    // MARK: - The socket commands

    private struct Room {
        let manager: WorkspaceManager, workspace: Workspace, window: UUID, owner: UUID, controller: TerminalController
    }

    private func withRoom(_ body: (Room) throws -> Void) throws {
        _ = NSApplication.shared
        let previous = AppDelegate.shared
        let app = AppDelegate()
        app.resignSnapshotWriterOverrideForTesting = {}
        defer { AppDelegate.shared = previous }
        let (manager, windowID) = (WorkspaceManager(), UUID())
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 320), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("cmux.main.\(windowID.uuidString)")
        app.registerMainWindow(window, windowId: windowID, workspaceManager: manager, sidebarState: SidebarState(), sidebarSelectionState: SidebarSelectionState())
        defer { app.debugUnregisterMainWindow(window); window.close() }
        let controller = TerminalController.makeForTesting()
        controller.setActiveWorkspaceManager(manager)
        let owner = try XCTUnwrap(workspace.focusedPanelId)
        defer { _ = OperatorOnlyBrowsers.shared.closed([owner]) }
        try body(Room(manager: manager, workspace: workspace, window: windowID, owner: owner, controller: controller))
    }

    private func page(_ room: Room, in workspace: Workspace) throws -> UUID {
        let area = try XCTUnwrap(workspace.bonsplitController.allPaneIds.first)
        return try XCTUnwrap(workspace.newBrowserSurface(inPane: area, focus: false,
            operatorOnly: OperatorOnlyBrowser(owner: room.owner, origin: "http://127.0.0.1:9"))).id
    }

    private func assertHeld(_ result: TerminalController.V2CallResult, _ what: String, line: UInt = #line) {
        guard case .err(OperatorOnlyHold.errorCode, OperatorOnlyHold.refusalMessage, _) = result else {
            return XCTFail("\(what): \(result)", line: line)
        }
    }

    private func v2(_ room: Room, _ method: String, _ params: [String: Any]) throws -> [String: Any] {
        let line = String(decoding: try JSONSerialization.data(withJSONObject: ["id": 1, "method": method, "params": params]), as: UTF8.self)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(room.controller.processCommandUsingSocketExecutionPolicy(line).utf8)) as? [String: Any])
    }

    func testNoSocketCloseTakesAHeldPageAndTheOperatorsDoes() throws {
        try withRoom { room in
            let me = try XCTUnwrap(HCLocalProcess.read(getpid())?.identity)
            let held = try page(room, in: room.workspace)
            XCTAssertTrue(OperatorOnlyBrowsers.shared.admits(owner: room.owner, hold: hold(mine, me)))
            let place = ["workspace_id": room.workspace.id.uuidString]
            let refused: [(String, [String: Any])] = [
                ("panel.close", ["panel_id": held.uuidString]), ("browser.panel.close", ["index": 0]),
                ("panel.action", ["action": "close_right", "panel_id": room.owner.uuidString]),
                ("panel.action", ["action": "close_others", "panel_id": room.owner.uuidString]),
            ]
            for (method, params) in refused {
                let answer = try v2(room, method, params.merging(place) { a, _ in a })
                XCTAssertEqual((answer["error"] as? [String: Any])?["code"] as? String, OperatorOnlyHold.errorCode, "\(method) \(answer)")
                XCTAssertNotNil(room.workspace.panels[held], method)
            }
            let named = try v2(room, "browser.panel.close", ["panel_id": held.uuidString].merging(place) { a, _ in a })
            XCTAssertEqual((named["error"] as? [String: Any])?["code"] as? String, OperatorOnlyBrowser.errorCode, "no browser command names it at all")
            XCTAssertNotNil(room.workspace.panels[held])
            XCTAssertTrue(room.controller.closeSurface(held.uuidString).hasPrefix("ERROR: " + OperatorOnlyHold.refusalMessage))
            XCTAssertNotNil(room.workspace.panels[held])
            XCTAssertNil(TerminalController.heldPageRefusal(closing: room.workspace.panels.keys), "a workspace goes with its program")
            XCTAssertTrue(room.workspace.closePanel(held, force: true), "the operator's own close")
            XCTAssertNil(room.workspace.panels[held])
        }
    }

    // Moved away from its program first, the page would go with the workspace or window that is closed.
    func testNoWorkspaceOrWindowCloseTakesAHeldPageElsewhere() throws {
        try withRoom { room in
            let me = try XCTUnwrap(HCLocalProcess.read(getpid())?.identity)
            let away = room.manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
            let held = try page(room, in: away)
            XCTAssertTrue(OperatorOnlyBrowsers.shared.admits(owner: room.owner, hold: hold(mine, me)))
            let area = try XCTUnwrap(away.bonsplitController.allPaneIds.first)
            let beside = try XCTUnwrap(away.newBrowserSurface(inPane: area, focus: false, insertAtEnd: true)).id
            let place = ["workspace_id": away.id.uuidString]
            for (method, params) in [("workspace.close", place),
                                     ("panel.action", ["action": "close_left", "panel_id": beside.uuidString].merging(place) { a, _ in a }),
                                     ("workspace.action", ["action": "close_below", "workspace_id": room.workspace.id.uuidString]),
                                     ("workspace.action", ["action": "close_above", "workspace_id": room.workspace.id.uuidString])] {
                if params["action"] == "close_above" { XCTAssertTrue(room.manager.reorderWorkspace(workspaceId: away.id, toIndex: 0)) }
                let answer = try v2(room, method, params)
                XCTAssertEqual((answer["error"] as? [String: Any])?["code"] as? String, OperatorOnlyHold.errorCode, "\(method) \(answer)")
                XCTAssertNotNil(away.panels[held], method)
            }
            XCTAssertEqual(room.controller.closeWorkspace(away.id.uuidString), "ERROR: " + OperatorOnlyHold.refusalMessage)
            XCTAssertNotNil(away.panels[held])
            XCTAssertNil(room.controller.heldPageRefusal(closingWindow: room.window), "its program is in this window too")

            let plan = WorkspaceApplyPlan(version: 1, workspace: WorkspaceSpec(title: "restored"),
                                          layout: .pane(LayoutTreeSpec.AreaSpec(surfaceIds: ["s1"])), surfaces: [PanelSpec(id: "s1", kind: .terminal)])
            let restored = WorkspaceLayoutExecutor.applyToExistingWorkspace(
                plan, options: ApplyOptions(select: false),
                dependencies: WorkspaceLayoutExecutorDependencies(workspaceManager: room.manager, workspaceRefMinter: { "workspace:\($0)" },
                                                                  surfaceRefMinter: { "panel:\($0)" }, paneRefMinter: { "area:\($0)" }),
                existingWorkspaceId: away.id)
            XCTAssertEqual(restored.failures.map(\.code), [OperatorOnlyHold.errorCode], "a restore in place closes what it replaces")
            XCTAssertEqual(room.manager.workspaces.count, 2, "and it leaves no second copy")
            XCTAssertNotNil(away.panels[held])
        }
    }

    func testNoWindowOrScriptCloseTakesAHeldPageElsewhere() throws {
        try withRoom { room in
            let app = try XCTUnwrap(AppDelegate.shared), me = try XCTUnwrap(HCLocalProcess.read(getpid())?.identity)
            let (manager, windowID) = (WorkspaceManager(), UUID())
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 320), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.identifier = NSUserInterfaceItemIdentifier("cmux.main.\(windowID.uuidString)")
            app.registerMainWindow(window, windowId: windowID, workspaceManager: manager, sidebarState: SidebarState(), sidebarSelectionState: SidebarSelectionState())
            defer { app.debugUnregisterMainWindow(window); window.close() }
            let away = try XCTUnwrap(manager.selectedWorkspace), held = try page(room, in: away)
            XCTAssertTrue(OperatorOnlyBrowsers.shared.admits(owner: room.owner, hold: hold(mine, me)))

            let answer = try v2(room, "window.close", ["window_id": windowID.uuidString])
            XCTAssertEqual((answer["error"] as? [String: Any])?["code"] as? String, OperatorOnlyHold.errorCode, "\(answer)")
            XCTAssertEqual(room.controller.processCommandUsingSocketExecutionPolicy("close_window \(windowID.uuidString)"),
                           "ERROR: " + OperatorOnlyHold.refusalMessage)
            NSApplication.appleScriptEnabledForTesting = true
            defer { NSApplication.appleScriptEnabledForTesting = nil }
            for close in [ScriptWindow(windowId: windowID).handleCloseWindow, ScriptWorkspace(windowId: windowID, tabId: away.id).handleCloseTab] {
                let command = NSScriptCommand()
                _ = close(command)
                XCTAssertEqual(command.scriptErrorString, OperatorOnlyHold.refusalMessage)
            }
            XCTAssertNotNil(app.workspaceManagerFor(windowId: windowID))
            XCTAssertNotNil(away.panels[held])
        }
    }

    // The whole request, from a process c11 has proven to come from the owner's terminal.
    func testARequestWithoutTheHandleNeitherOpensNorRepointsNorCloses() throws {
        try withRoom { room in
            let key = HCTerminalKey(owningCoreID: "own", localAddress: "t1")
            let me = try XCTUnwrap(HCLocalProcess.read(getpid())?.identity)
            let command = Process()
            command.executableURL = URL(fileURLWithPath: "/bin/sleep"); command.arguments = ["30"]
            try command.run()
            defer { command.terminate(); command.waitUntilExit() }
            let peer = try XCTUnwrap(HCLocalProcess.read(command.processIdentifier)?.identity)
            let revision = HCRevision(connectionGeneration: 1, sequence: 1)
            let build = HCBuildIdentity(pin: .current, executablePath: "/owned/hc", fileIdentity:
                HCFileIdentity(device: 1, inode: 2, size: 3, modifiedSeconds: 4, modifiedNanoseconds: 0),
                process: HCProcessIdentity(pid: 50, startTimeMicroseconds: 1), coreID: "own", protocolGeneration: 1)
            let record = HCTerminalRecord(key: key, state: .running, machineAvailability: .local, pid: me.pid, localProcessIdentity: me)
            let context = SocketCommandContext(
                method: "browser.open_split", allowsFocus: false, callerPanelId: room.owner, callerPID: peer.pid,
                hcInventory: HCInventorySnapshot(readiness: .ready(revision), revision: revision, records: [key: record],
                                                 buildIdentity: build, panelBindings: [room.owner: key]),
                verifiedHCTerminal: HCVerifiedTerminal(key: key, rootIdentity: me, peerIdentity: peer))
            func ask(_ handle: String?, _ more: [String: Any] = [:]) -> TerminalController.V2CallResult {
                var params: [String: Any] = ["operator_only": true, "private_url": true, "url": "http://127.0.0.1:9/?token=x"]
                params.merge(more) { $1 }
                if let handle { params["page_handle"] = handle }
                return SocketCommandContext.withContext(context) { room.controller.v2BrowserOpenSplit(params: params) }
            }
            func opened(_ result: TerminalController.V2CallResult) -> String? {
                guard case .ok(let value) = result else { return "\(result)" }
                return (value as? [String: Any])?["opened"] as? String
            }
            guard case .err("invalid_params", _, _) = ask("short") else { return XCTFail("a bad handle") }
            XCTAssertEqual(opened(ask(mine, ["hold_only": true])), "none", "the hold comes before the page")
            XCTAssertEqual(OperatorOnlyBrowsers.shared.panels(of: room.owner), [])
            assertHeld(ask(nil), "an open")
            XCTAssertEqual(OperatorOnlyBrowsers.shared.panels(of: room.owner), [])

            let held = try page(room, in: room.workspace)
            @MainActor func origin() -> String? { room.workspace.browserPanel(for: held)?.operatorOnly?.origin }
            for (what, more) in [("a re-point", [:]), ("another address there", ["url": "http://127.0.0.1:9/other?token=x"]),
                                 ("storage", ["local_storage": ["k": "v"], "if_open": true]), ("a close", ["close": true])] as [(String, [String: Any])] {
                for handle in [nil, other] {
                    assertHeld(ask(handle, ["url": "http://127.0.0.1:8/?token=x"].merging(more) { $1 }), what)
                    XCTAssertEqual(origin(), "http://127.0.0.1:9", what)
                }
            }
            XCTAssertEqual(opened(ask(mine, ["url": "http://127.0.0.1:8/?token=x"])), "existing")
            XCTAssertEqual(origin(), "http://127.0.0.1:8")
            XCTAssertEqual(opened(ask(mine, ["close": true])), "none")
            XCTAssertNil(room.workspace.panels[held])
        }
    }
}
