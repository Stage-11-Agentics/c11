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
        let panel = UUID(), owner = UUID()
        OperatorOnlyBrowsers.shared.register(panel, owner: owner)
        defer { _ = OperatorOnlyBrowsers.shared.closed([panel]) }
        for method in ["browser.eval", "browser.click", "browser.navigate", "browser.snapshot", "browser.fill", "browser.screenshot",
                       "browser.cookies.get", "browser.state.save", "browser.storage.get", "browser.focus_webview", "browser.reload"] {
            for key in ["surface_id", "panel_id", "tab_id"] {
                guard case .err(let code, _, _)? = TerminalController.showViewerBrowserRefusal(method: method, params: [key: panel.uuidString]) else {
                    XCTFail("\(method) by \(key)"); continue
                }
                XCTAssertEqual(code, OperatorOnlyBrowser.errorCode)
            }
        }
        XCTAssertNil(TerminalController.showViewerBrowserRefusal(method: "browser.eval", params: ["surface_id": owner.uuidString]))
    }

    func testAnOwnersCloseNamesOnlyItsOwnPanel() {
        let index = OperatorOnlyBrowsers()
        let (a, b, ownerA, ownerB) = (UUID(), UUID(), UUID(), UUID())
        index.register(a, owner: ownerA)
        index.register(b, owner: ownerB)
        XCTAssertEqual(index.panels(of: ownerA), [a])
        XCTAssertEqual(index.closed([ownerA]), [a])
        XCTAssertEqual(index.closed([a]), [])
        XCTAssertFalse(index.contains(a))
        XCTAssertEqual(index.panels(of: ownerB), [b])
        XCTAssertEqual(index.closed([b, ownerB]), [], "closed together, nothing is left to close")
    }

    func testThePanelShowsAndSavesTheBareAddressAndKeepsItsOwnStore() {
        let owner = UUID()
        let panel = BrowserPanel(workspaceId: UUID(), operatorOnly: OperatorOnlyBrowser(owner: owner))
        defer { panel.close(); _ = OperatorOnlyBrowsers.shared.closed([panel.id]) }
        XCTAssertTrue(panel.refusesAutomation)
        XCTAssertTrue(OperatorOnlyBrowsers.shared.contains(panel.id))
        let store = OperatorOnlyBrowser.dataStore(remoteWorkspace: nil)
        XCTAssertTrue(panel.webView.configuration.websiteDataStore === store)
        XCTAssertFalse(store === WKWebsiteDataStore.default())

        panel.loadPrivately(address, localStorage: ["k": "v"])
        XCTAssertEqual(panel.currentURL?.absoluteString, "http://127.0.0.1:5151/")
        XCTAssertFalse(panel.preferredURLStringForOmnibar()?.contains("SECRET") ?? false)
        let history = panel.sessionNavigationHistorySnapshot()
        XCTAssertFalse("\(history)".contains("SECRET"))
        XCTAssertFalse("\(BrowserHistoryStore.shared.entries)".contains("SECRET"))
        XCTAssertNotEqual(OperatorOnlyBrowser.storeIdentifier(remoteWorkspace: owner), OperatorOnlyBrowser.storeIdentifier(remoteWorkspace: nil))
    }

    func testTheOwnerSurvivesASessionSnapshot() throws {
        let owner = UUID()
        var snapshot = SessionBrowserPanelSnapshot(urlString: "http://127.0.0.1:5151/", profileID: nil, shouldRenderWebView: true,
                                                   pageZoom: 1, developerToolsVisible: false, backHistoryURLStrings: nil, forwardHistoryURLStrings: nil)
        XCTAssertNil(try roundTrip(snapshot).operatorOnlyOwner)
        snapshot.operatorOnlyOwner = owner
        XCTAssertEqual(try roundTrip(snapshot).operatorOnlyOwner, owner)
    }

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
}
