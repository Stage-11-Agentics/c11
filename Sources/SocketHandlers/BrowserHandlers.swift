import AppKit
import Carbon.HIToolbox
import CryptoKit
import Foundation
import Bonsplit
import WebKit

/// Gate the worker-side browser await against a timeout racing a queued main
/// invocation or a late WebKit completion. WebKit has no cancellation API for
/// an in-flight JavaScript evaluation, so the only safe cancellation boundary
/// is to prevent work that has not started and ignore callbacks after the
/// socket operation has already timed out.
private final class V2BrowserAwaitGate {
    private let lock = NSLock()
    private var cancelled = false
    private var completed = false
    private var began = false

    func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, !completed else { return false }
        began = true
        return true
    }

    /// Cancels the work only if it has not begun, so a caller can say truthfully
    /// that nothing started. Returns false when the work had already begun.
    func abandonIfNotBegun() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !began else { return false }
        cancelled = true
        return true
    }

    func complete() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, !completed else { return false }
        completed = true
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

// C11-159: per-domain socket handler unit extracted verbatim from
// TerminalController.swift. Mechanical relocation, zero behavior change.
// Browser is split across two files to stay under the per-file size ceiling;
// its handler methods are internal (not private) because the v2DispatchBrowser
// slice and the methods now span both files.
extension TerminalController {
    nonisolated static let defaultBrowserProfileOperationTimeout: TimeInterval = 8


    /// The main-actor snapshot passed to a browser worker-policy handler. The
    /// web view itself is only touched by the worker through helpers that hop
    /// each WebKit call back to main; all routing/model values are immutable
    /// snapshots captured before the worker starts waiting.
    struct V2BrowserOffMainTarget {
        let workspaceId: UUID
        let surfaceId: UUID
        let browserPanel: BrowserPanel
        let webView: WKWebView
        let cookieStore: WKHTTPCookieStore
        let currentURL: URL?
        let frameSelector: String?
        let resolvedSelector: String?
        let telemetryBootstrap: String
        let dialogBootstrap: String
        let hasIssuedLoad: Bool
        let responseEnvelope: [String: Any]
    }

    enum V2BrowserOffMainTargetOutcome {
        case ready(V2BrowserOffMainTarget)
        case result(V2CallResult)
    }

    enum V2BrowserProfileResolution {
        case none
        case profile(BrowserProfileDefinition)
        case error(V2CallResult)
    }

    func v2DispatchBrowser(_ method: String, id: Any?, params: [String: Any]) -> String {
        // B006: callback waits must never enter the main-route dispatcher.
        if Self.executionPolicy(forV2Method: method) == .socketWorker {
            return v2Error(id: id, code: "invalid_dispatch", message: "\(method) must run on the socket worker")
        }
        switch method {
        case "browser.url.get":
            return v2Result(id: id, self.v2BrowserGetURL(params: params))
        case "browser.focus_webview":
            return v2Result(id: id, self.v2BrowserFocusWebView(params: params))
        case "browser.is_webview_focused":
            return v2Result(id: id, self.v2BrowserIsWebViewFocused(params: params))
        case "browser.keep_live":
            return v2Result(id: id, self.v2BrowserKeepLive(params: params))
        case "browser.get.title":
            return v2Result(id: id, self.v2BrowserGetTitle(params: params))
        case "browser.frame.main":
            return v2Result(id: id, self.v2BrowserFrameMain(params: params))
        case "browser.panel.new":
            return v2Result(id: id, self.v2BrowserPanelNew(params: params))
        case "browser.panel.list":
            return v2Result(id: id, self.v2BrowserPanelList(params: params))
        case "browser.panel.switch":
            return v2Result(id: id, self.v2BrowserPanelSwitch(params: params))
        case "browser.panel.close":
            return v2Result(id: id, self.v2BrowserPanelClose(params: params))
        case "browser.viewport.set":
            return v2Result(id: id, self.v2BrowserViewportSet(params: params))
        case "browser.geolocation.set":
            return v2Result(id: id, self.v2BrowserGeolocationSet(params: params))
        case "browser.offline.set":
            return v2Result(id: id, self.v2BrowserOfflineSet(params: params))
        case "browser.trace.start":
            return v2Result(id: id, self.v2BrowserTraceStart(params: params))
        case "browser.trace.stop":
            return v2Result(id: id, self.v2BrowserTraceStop(params: params))
        case "browser.network.route":
            return v2Result(id: id, self.v2BrowserNetworkRoute(params: params))
        case "browser.network.unroute":
            return v2Result(id: id, self.v2BrowserNetworkUnroute(params: params))
        case "browser.network.requests":
            return v2Result(id: id, self.v2BrowserNetworkRequests(params: params))
        case "browser.screencast.start":
            return v2Result(id: id, self.v2BrowserScreencastStart(params: params))
        case "browser.screencast.stop":
            return v2Result(id: id, self.v2BrowserScreencastStop(params: params))
        case "browser.input_mouse":
            return v2Result(id: id, self.v2BrowserInputMouse(params: params))
        case "browser.input_keyboard":
            return v2Result(id: id, self.v2BrowserInputKeyboard(params: params))
        case "browser.input_touch":
            return v2Result(id: id, self.v2BrowserInputTouch(params: params))
        case "browser.profiles.list", "browser.profiles.add", "browser.profiles.rename",
             "browser.profiles.clear", "browser.profiles.delete":
            // Profile verbs are registered in the browser domain for
            // discovery, but their worker policy is mandatory: clear/delete
            // wait off-main for WebKit completion and must never be routed
            // through this main-actor switch.
            return v2Error(
                id: id,
                code: "invalid_dispatch",
                message: "\(method) must run on the socket worker"
            )
        default:
            return v2Error(id: id, code: "method_not_found", message: "Unknown method")
        }
    }

    nonisolated func v2DispatchBrowserAwaitWorker(_ method: String, id: Any?, params: [String: Any]) -> String {
        switch method {
        case "browser.open_split":
            return v2Result(id: id, v2BrowserOpenSplit(params: params))
        case "browser.navigate":
            return v2Result(id: id, v2BrowserNavigate(params: params))
        case "browser.back":
            return v2Result(id: id, v2BrowserBack(params: params))
        case "browser.forward":
            return v2Result(id: id, v2BrowserForward(params: params))
        case "browser.reload":
            return v2Result(id: id, v2BrowserReload(params: params))
        case "browser.snapshot":
            return v2Result(id: id, v2BrowserSnapshot(params: params))
        case "browser.click":
            return v2Result(id: id, v2BrowserClick(params: params))
        case "browser.dblclick":
            return v2Result(id: id, v2BrowserDblClick(params: params))
        case "browser.hover":
            return v2Result(id: id, v2BrowserHover(params: params))
        case "browser.focus":
            return v2Result(id: id, v2BrowserFocusElement(params: params))
        case "browser.type":
            return v2Result(id: id, v2BrowserType(params: params))
        case "browser.fill":
            return v2Result(id: id, v2BrowserFill(params: params))
        case "browser.press":
            return v2Result(id: id, v2BrowserPress(params: params))
        case "browser.keydown":
            return v2Result(id: id, v2BrowserKeyDown(params: params))
        case "browser.keyup":
            return v2Result(id: id, v2BrowserKeyUp(params: params))
        case "browser.check":
            return v2Result(id: id, v2BrowserCheck(params: params, checked: true))
        case "browser.uncheck":
            return v2Result(id: id, v2BrowserCheck(params: params, checked: false))
        case "browser.select":
            return v2Result(id: id, v2BrowserSelect(params: params))
        case "browser.scroll":
            return v2Result(id: id, v2BrowserScroll(params: params))
        case "browser.scroll_into_view":
            return v2Result(id: id, v2BrowserScrollIntoView(params: params))
        case "browser.screenshot":
            return v2Result(id: id, v2BrowserScreenshot(params: params))
        case "browser.get.text":
            return v2Result(id: id, v2BrowserGetText(params: params))
        case "browser.get.html":
            return v2Result(id: id, v2BrowserGetHTML(params: params))
        case "browser.get.value":
            return v2Result(id: id, v2BrowserGetValue(params: params))
        case "browser.get.attr":
            return v2Result(id: id, v2BrowserGetAttr(params: params))
        case "browser.get.count":
            return v2Result(id: id, v2BrowserGetCount(params: params))
        case "browser.get.box":
            return v2Result(id: id, v2BrowserGetBox(params: params))
        case "browser.get.styles":
            return v2Result(id: id, v2BrowserGetStyles(params: params))
        case "browser.is.visible":
            return v2Result(id: id, v2BrowserIsVisible(params: params))
        case "browser.is.enabled":
            return v2Result(id: id, v2BrowserIsEnabled(params: params))
        case "browser.is.checked":
            return v2Result(id: id, v2BrowserIsChecked(params: params))
        case "browser.find.role":
            return v2Result(id: id, v2BrowserFindRole(params: params))
        case "browser.find.text":
            return v2Result(id: id, v2BrowserFindText(params: params))
        case "browser.find.label":
            return v2Result(id: id, v2BrowserFindLabel(params: params))
        case "browser.find.placeholder":
            return v2Result(id: id, v2BrowserFindPlaceholder(params: params))
        case "browser.find.alt":
            return v2Result(id: id, v2BrowserFindAlt(params: params))
        case "browser.find.title":
            return v2Result(id: id, v2BrowserFindTitle(params: params))
        case "browser.find.testid":
            return v2Result(id: id, v2BrowserFindTestId(params: params))
        case "browser.find.first":
            return v2Result(id: id, v2BrowserFindFirst(params: params))
        case "browser.find.last":
            return v2Result(id: id, v2BrowserFindLast(params: params))
        case "browser.find.nth":
            return v2Result(id: id, v2BrowserFindNth(params: params))
        case "browser.frame.select":
            return v2Result(id: id, v2BrowserFrameSelect(params: params))
        case "browser.dialog.accept":
            return v2Result(id: id, v2BrowserDialogRespond(params: params, accept: true))
        case "browser.dialog.dismiss":
            return v2Result(id: id, v2BrowserDialogRespond(params: params, accept: false))
        case "browser.storage.get":
            return v2Result(id: id, v2BrowserStorageGet(params: params))
        case "browser.storage.set":
            return v2Result(id: id, v2BrowserStorageSet(params: params))
        case "browser.storage.clear":
            return v2Result(id: id, v2BrowserStorageClear(params: params))
        case "browser.console.list":
            return v2Result(id: id, v2BrowserConsoleList(params: params))
        case "browser.console.clear":
            return v2Result(id: id, v2BrowserConsoleClear(params: params))
        case "browser.errors.list":
            return v2Result(id: id, v2BrowserErrorsList(params: params))
        case "browser.highlight":
            return v2Result(id: id, v2BrowserHighlight(params: params))
        case "browser.addinitscript":
            return v2Result(id: id, v2BrowserAddInitScript(params: params))
        case "browser.addscript":
            return v2Result(id: id, v2BrowserAddScript(params: params))
        case "browser.addstyle":
            return v2Result(id: id, v2BrowserAddStyle(params: params))
        default:
            return v2Error(id: id, code: "method_not_found", message: "Unknown browser worker method")
        }
    }

    @MainActor
    func v2ResolveBrowserProfileParam(_ raw: String?) -> V2BrowserProfileResolution {
        guard let raw else { return .none }
        switch BrowserProfileStore.shared.resolveProfile(raw) {
        case .found(let profile):
            return .profile(profile)
        case .notFound:
            return .error(.err(
                code: "not_found",
                message: String(localized: "browser.profile.error.notFound", defaultValue: "Browser profile not found"),
                data: ["profile": raw]
            ))
        case .ambiguous:
            return .error(.err(
                code: "ambiguous",
                message: String(localized: "browser.profile.error.ambiguous", defaultValue: "Browser profile name is ambiguous"),
                data: ["profile": raw]
            ))
        }
    }

    @MainActor
    func v2ResolveBrowserProfileParam(params: [String: Any]) -> V2BrowserProfileResolution {
        guard let value = params["profile"] else { return .none }
        guard let raw = value as? String else {
            return .error(.err(
                code: "invalid_params",
                message: String(localized: "browser.profile.error.invalidSelection", defaultValue: "--profile must be a non-empty string"),
                data: nil
            ))
        }
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            return .error(.err(
                code: "invalid_params",
                message: String(localized: "browser.profile.error.invalidSelection", defaultValue: "--profile must be a non-empty string"),
                data: nil
            ))
        }
        return v2ResolveBrowserProfileParam(normalized)
    }

    @MainActor
    func v2BrowserProfilePayload(_ profile: BrowserProfileDefinition, inUse: Bool) -> [String: Any] {
        [
            "id": profile.id.uuidString,
            "name": profile.displayName,
            "built_in": profile.isBuiltInDefault,
            "in_use": inUse
        ]
    }

    nonisolated func v2BrowserProfileMainHop(
        _ body: @escaping @MainActor () -> V2CallResult
    ) -> V2CallResult {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { body() }
        }

        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: V2CallResult = .err(
            code: "internal_error",
            message: String(localized: "browser.profile.error.internal", defaultValue: "Failed to handle browser profile command"),
            data: nil
        )
        Task { @MainActor in
            result = body()
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + 2.0) == .success else {
            return .err(
                code: "main_thread_timeout",
                message: String(localized: "browser.profile.error.mainThreadTimeout", defaultValue: "Main thread did not respond within deadline"),
                data: nil
            )
        }
        return result
    }

    nonisolated func v2BrowserProfileError(_ error: BrowserProfileOperationError) -> V2CallResult {
        switch error {
        case .notFound:
            return .err(
                code: "not_found",
                message: String(localized: "browser.profile.error.notFound", defaultValue: "Browser profile not found"),
                data: nil
            )
        case .ambiguous:
            return .err(
                code: "ambiguous",
                message: String(localized: "browser.profile.error.ambiguous", defaultValue: "Browser profile name is ambiguous"),
                data: nil
            )
        case .invalidName:
            return .err(
                code: "invalid_params",
                message: String(localized: "browser.profile.error.invalidName", defaultValue: "Browser profile name cannot be empty"),
                data: nil
            )
        case .alreadyExists:
            return .err(
                code: "already_exists",
                message: String(localized: "browser.profile.error.alreadyExists", defaultValue: "A browser profile with that name already exists"),
                data: nil
            )
        case .builtIn:
            return .err(
                code: "built_in",
                message: String(localized: "browser.profile.error.builtIn", defaultValue: "The built-in browser profile cannot be changed"),
                data: nil
            )
        case .inUse:
            return .err(
                code: "in_use",
                message: String(localized: "browser.profile.error.inUse", defaultValue: "The browser profile is in use"),
                data: nil
            )
        case .busy:
            return .err(
                code: "busy",
                message: String(localized: "browser.profile.error.busy", defaultValue: "The browser profile has an operation in progress"),
                data: nil
            )
        case .operationFailed:
            return .err(
                code: "operation_failed",
                message: String(localized: "browser.profile.error.operationFailed", defaultValue: "Browser profile cleanup failed"),
                data: nil
            )
        }
    }

    /// `timeout` bounds the whole call. `beginTimeout` (default `timeout`) bounds
    /// only the wait for main to start a clear or delete; a test passes a longer
    /// one so a busy main cannot pre-empt the path it means to exercise.
    nonisolated func v2BrowserProfileCommand(
        method: String,
        params: [String: Any],
        timeout: TimeInterval = TerminalController.defaultBrowserProfileOperationTimeout,
        beginTimeout: TimeInterval? = nil
    ) -> V2CallResult {
        switch method {
        case "browser.profiles.list":
            return v2BrowserProfileMainHop { @MainActor in
                let inUse = AppDelegate.shared?.liveBrowserProfileIDs() ?? []
                let profiles = BrowserProfileStore.shared.profiles.map {
                    self.v2BrowserProfilePayload($0, inUse: inUse.contains($0.id))
                }
                return .ok(["profiles": profiles])
            }

        case "browser.profiles.add":
            guard let rawName = v2String(params, "name") else {
                return .err(
                    code: "invalid_params",
                    message: String(localized: "browser.profile.error.invalidName", defaultValue: "Browser profile name cannot be empty"),
                    data: nil
                )
            }
            return v2BrowserProfileMainHop { @MainActor in
                let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return .err(code: "invalid_params", message: String(localized: "browser.profile.error.invalidName", defaultValue: "Browser profile name cannot be empty"), data: nil) }
                guard !BrowserProfileStore.shared.profiles.contains(where: { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }) else {
                    return .err(code: "already_exists", message: String(localized: "browser.profile.error.alreadyExists", defaultValue: "A browser profile with that name already exists"), data: nil)
                }
                guard let profile = BrowserProfileStore.shared.createProfile(named: name, recordsLastUsed: false) else {
                    return .err(code: "operation_failed", message: String(localized: "browser.profile.error.operationFailed", defaultValue: "Browser profile cleanup failed"), data: nil)
                }
                return .ok(self.v2BrowserProfilePayload(profile, inUse: false))
            }

        case "browser.profiles.rename":
            guard let rawProfile = v2String(params, "profile"),
                  let rawName = v2String(params, "name") else {
                return .err(code: "invalid_params", message: String(localized: "browser.profile.error.invalidParams", defaultValue: "Missing profile or name"), data: nil)
            }
            return v2BrowserProfileMainHop { @MainActor in
                switch self.v2ResolveBrowserProfileParam(rawProfile) {
                case .error(let error): return error
                case .none: return .err(code: "invalid_params", message: String(localized: "browser.profile.error.invalidParams", defaultValue: "Missing profile"), data: nil)
                case .profile(let profile):
                    let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return .err(code: "invalid_params", message: String(localized: "browser.profile.error.invalidName", defaultValue: "Browser profile name cannot be empty"), data: nil) }
                    guard !profile.isBuiltInDefault else { return self.v2BrowserProfileError(.builtIn) }
                    guard !BrowserProfileStore.shared.isReserved(profile.id) else { return self.v2BrowserProfileError(.busy) }
                    guard !BrowserProfileStore.shared.profiles.contains(where: { $0.id != profile.id && $0.displayName.caseInsensitiveCompare(name) == .orderedSame }) else {
                        return self.v2BrowserProfileError(.alreadyExists)
                    }
                    guard BrowserProfileStore.shared.renameProfile(id: profile.id, to: name),
                          let renamed = BrowserProfileStore.shared.profileDefinition(id: profile.id) else {
                        return self.v2BrowserProfileError(.operationFailed)
                    }
                    let inUse = AppDelegate.shared?.liveBrowserProfileIDs().contains(profile.id) ?? false
                    return .ok(self.v2BrowserProfilePayload(renamed, inUse: inUse))
                }
            }

        case "browser.profiles.clear", "browser.profiles.delete":
            guard let rawProfile = v2String(params, "profile") else {
                return .err(code: "invalid_params", message: String(localized: "browser.profile.error.invalidParams", defaultValue: "Missing profile"), data: nil)
            }
            guard v2Bool(params, "confirm") == true else {
                return .err(
                    code: "confirmation_required",
                    message: String(localized: "browser.profile.error.confirmationRequired", defaultValue: "Pass --yes to confirm this destructive browser profile operation"),
                    data: nil
                )
            }

            let deleting = method == "browser.profiles.delete"
            let deadline = DispatchTime.now() + timeout
            let gate = V2BrowserAwaitGate()
            let begun = DispatchSemaphore(value: 0)
            let semaphore = DispatchSemaphore(value: 0)
            let lock = NSLock()
            nonisolated(unsafe) var response: V2CallResult = .err(
                code: "operation_pending",
                message: String(localized: "browser.profile.error.operationPending", defaultValue: "Browser profile cleanup is still in progress"),
                data: ["profile": rawProfile]
            )

            Task { @MainActor in
                guard gate.begin() else { return }
                begun.signal()

                let resolution = self.v2ResolveBrowserProfileParam(rawProfile)
                guard case .profile(let profile) = resolution else {
                    let error: V2CallResult
                    switch resolution {
                    case .error(let result): error = result
                    case .none: error = .err(code: "invalid_params", message: String(localized: "browser.profile.error.invalidParams", defaultValue: "Missing profile"), data: nil)
                    case .profile: error = .err(code: "internal_error", message: String(localized: "browser.profile.error.internal", defaultValue: "Invalid profile resolution"), data: nil)
                    }
                    guard gate.complete() else { return }
                    lock.lock(); response = error; lock.unlock()
                    semaphore.signal()
                    return
                }

                let inUse = AppDelegate.shared?.liveBrowserProfileIDs().contains(profile.id) ?? false
                let completion: (Result<Void, BrowserProfileOperationError>) -> Void = { result in
                    guard gate.complete() else { return }
                    let next: V2CallResult
                    switch result {
                    case .success:
                        next = .ok([
                            "profile_id": profile.id.uuidString,
                            deleting ? "deleted" : "cleared": true
                        ])
                    case .failure(let error):
                        next = self.v2BrowserProfileError(error)
                    }
                    lock.lock(); response = next; lock.unlock()
                    semaphore.signal()
                }

                let start = deleting
                    ? BrowserProfileStore.shared.beginDelete(id: profile.id, inUse: inUse, completion: completion)
                    : BrowserProfileStore.shared.beginClear(id: profile.id, inUse: inUse, completion: completion)
                if case .failed(let error) = start {
                    guard gate.complete() else { return }
                    lock.lock(); response = self.v2BrowserProfileError(error); lock.unlock()
                    semaphore.signal()
                }
            }

            // C11H-331: a main that never started the hop reserved nothing and
            // never will, so the reply says the main thread timed out (safe to
            // retry), not that cleanup is in progress.
            if begun.wait(timeout: .now() + (beginTimeout ?? timeout)) == .timedOut, gate.abandonIfNotBegun() {
                return .err(
                    code: "main_thread_timeout",
                    message: String(localized: "browser.profile.error.mainThreadTimeout", defaultValue: "Main thread did not respond within deadline"),
                    data: ["profile": rawProfile]
                )
            }
            guard semaphore.wait(timeout: deadline) == .success else {
                gate.cancel()
                lock.lock()
                defer { lock.unlock() }
                return response
            }
            lock.lock()
            defer { lock.unlock() }
            return response

        default:
            return .err(code: "method_not_found", message: String(localized: "browser.profile.error.unknownMethod", defaultValue: "Unknown browser profile method"), data: nil)
        }
    }

    func v2BrowserWithPanel(
        params: [String: Any],
        _ body: (_ workspaceManager: WorkspaceManager, _ workspace: Workspace, _ surfaceId: UUID, _ browserPanel: BrowserPanel) -> V2CallResult
    ) -> V2CallResult {
        var result: V2CallResult = .err(code: "internal_error", message: "Browser operation failed", data: nil)
        v2MainSync {
            guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
                result = .err(code: "unavailable", message: "TabManager not available", data: nil)
                return
            }
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let surfaceId = v2UUID(params, "surface_id") ?? ws.focusedPanelId
            guard let surfaceId else {
                result = .err(code: "not_found", message: "No focused browser panel", data: nil)
                return
            }
            guard let browserPanel = ws.browserPanel(for: surfaceId) else {
                result = .err(code: "invalid_params", message: "Panel is not a browser", data: ["surface_id": surfaceId.uuidString])
                return
            }
            if let refusal = Self.automationRefusal(browserPanel) {
                result = refusal
                return
            }
            result = body(workspaceManager, ws, surfaceId, browserPanel)
        }
        return result
    }

    /// Resolve the main-actor portion of a worker-policy browser request. The
    /// worker must not carry the `v2BrowserWithPanel` body through `v2MainSync`,
    /// because that body may wait for WebKit or a notification. Keep this
    /// phase deliberately limited to routing, guards, and immutable snapshots.
    /// `activates`: the command acts on the page (navigation, a click, key or
    /// form input, a script) or waits for a download, so a download in the
    /// next 10 s may proceed (C11H-377). A read never passes it.
    @MainActor
    func v2ResolveBrowserOffMainTargetOnMain(
        params: [String: Any],
        requireDocument: Bool,
        selectorRaw: String? = nil,
        activates: Bool = false
    ) -> V2BrowserOffMainTargetOutcome {
        // Worker-policy methods bypass processV2Command's normal ref refresh.
        // Refresh before resolving a handle so a first worker call cannot fall
        // through to the focused surface.
        v2RefreshKnownRefs()

        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .result(.err(code: "unavailable", message: "TabManager not available", data: nil))
        }
        guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager) else {
            return .result(.err(code: "not_found", message: "Workspace not found", data: nil))
        }
        let surfaceId = v2UUID(params, "surface_id") ?? ws.focusedPanelId
        guard let surfaceId else {
            return .result(.err(code: "not_found", message: "No focused browser panel", data: nil))
        }
        guard let browserPanel = ws.browserPanel(for: surfaceId) else {
            return .result(.err(
                code: "invalid_params",
                message: "Panel is not a browser",
                data: ["surface_id": surfaceId.uuidString]
            ))
        }
        if let refusal = Self.automationRefusal(browserPanel) { return .result(refusal) }
        // C11H-377: a local agent acting on this panel (the relay refuses
        // every browser method) opens its download window; a read does not.
        if activates { browserPanel.noteLocalBrowserCommand() }

        if requireDocument,
           let refusal = v2BrowserNoDocumentResultIfNeeded(browserPanel: browserPanel, surfaceId: surfaceId) {
            return .result(refusal)
        }

        let resolvedSelector: String?
        if let selectorRaw {
            guard let selector = v2BrowserResolveSelector(selectorRaw, surfaceId: surfaceId) else {
                return .result(.err(
                    code: "not_found",
                    message: "Element reference not found",
                    data: ["selector": selectorRaw]
                ))
            }
            resolvedSelector = selector
        } else {
            resolvedSelector = nil
        }

        return .ready(V2BrowserOffMainTarget(
            workspaceId: ws.id,
            surfaceId: surfaceId,
            browserPanel: browserPanel,
            webView: browserPanel.webView,
            cookieStore: browserPanel.webView.configuration.websiteDataStore.httpCookieStore,
            currentURL: browserPanel.currentURL,
            frameSelector: v2BrowserCurrentFrameSelector(surfaceId: surfaceId),
            resolvedSelector: resolvedSelector,
            telemetryBootstrap: BrowserPanel.telemetryHookBootstrapScriptSource,
            dialogBootstrap: BrowserPanel.dialogTelemetryHookBootstrapScriptSource,
            hasIssuedLoad: Self.v2BrowserWebViewHasIssuedLoad(browserPanel.webView),
            responseEnvelope: [
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId)
            ]
        ))
    }

    /// Synchronous worker-side bridge for the bounded main-actor setup phase.
    /// It is intentionally separate from `v2MainSync`: the worker waits for a
    /// short actor turn, then performs the potentially long browser await
    /// without holding main.
    nonisolated func v2ResolveBrowserOffMainTarget(
        params: [String: Any],
        requireDocument: Bool,
        selectorRaw: String? = nil,
        activates: Bool = false
    ) -> V2BrowserOffMainTargetOutcome {
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                v2ResolveBrowserOffMainTargetOnMain(
                    params: params,
                    requireDocument: requireDocument,
                    selectorRaw: selectorRaw,
                    activates: activates
                )
            }
        }

        return v2BrowserMainHop {
            self.v2ResolveBrowserOffMainTargetOnMain(
                params: params,
                requireDocument: requireDocument,
                selectorRaw: selectorRaw,
                activates: activates
            )
        } ?? .result(v2BrowserMainHopTimeoutResult())
    }

    nonisolated func v2BrowserMainHopTimeoutResult() -> V2CallResult {
        .err(code: "main_thread_timeout",
             message: String(localized: "browser.profile.error.mainThreadTimeout",
                             defaultValue: "Main thread did not respond within deadline"),
             data: nil)
    }

    /// Routing and model mutations only. Never put a callback wait in this
    /// closure: the worker owns every WebKit completion wait (C11-209/B006).
    nonisolated func v2BrowserMainHop<T>(
        timeout: TimeInterval = 10.0,
        _ body: @escaping @MainActor () -> T
    ) -> T? {
        if Thread.isMainThread { return MainActor.assumeIsolated { body() } }
        let gate = V2BrowserAwaitGate()
        let value: T? = v2AwaitCallback(timeout: timeout) { finish in
            Task { @MainActor in
                guard gate.begin() else { return }
                let result = body()
                guard gate.complete() else { return }
                finish(result)
            }
        }
        if case .none = value { gate.cancel() }
        return value
    }

    nonisolated func v2BrowserWithWorkerPanel(
        params: [String: Any],
        requireDocument: Bool,
        selectorRaw: String? = nil,
        activates: Bool = false,
        _ body: (V2BrowserOffMainTarget) -> V2CallResult
    ) -> V2CallResult {
        assert(!Thread.isMainThread, "Browser callback commands require a socket worker")
        switch v2ResolveBrowserOffMainTarget(params: params, requireDocument: requireDocument,
                                            selectorRaw: selectorRaw, activates: activates) {
        case .result(let result): return result
        case .ready(let target): return body(target)
        }
    }

    @MainActor
    func v2AppendBrowserDownloadEventOnMain(surfaceId: UUID, event: [String: Any]) {
        var queue = v2BrowserDownloadEventsBySurface[surfaceId] ?? []
        queue.append(event)
        v2BrowserDownloadEventsBySurface[surfaceId] = queue
    }

    @MainActor
    func v2PopBrowserDownloadEventOnMain(surfaceId: UUID) -> [String: Any]? {
        var queue = v2BrowserDownloadEventsBySurface[surfaceId] ?? []
        guard !queue.isEmpty else { return nil }
        let event = queue.removeFirst()
        v2BrowserDownloadEventsBySurface[surfaceId] = queue
        return event
    }

    /// Consume the event queue from a worker-policy handler without carrying a
    /// browser wait through `v2MainSync`. The queue remains main-actor-owned;
    /// this bridge is only the short read/pop phase after the wait completes.
    nonisolated func v2PopBrowserDownloadEventOffMain(surfaceId: UUID) -> [String: Any]? {
        v2BrowserMainHop { self.v2PopBrowserDownloadEventOnMain(surfaceId: surfaceId) } ?? nil
    }

    nonisolated func v2JSONLiteral(_ value: Any) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [value], options: []),
           let text = String(data: data, encoding: .utf8),
           text.count >= 2 {
            return String(text.dropFirst().dropLast())
        }
        if let s = value as? String {
            return "\"\(s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\""
        }
        return "null"
    }

    nonisolated func v2NormalizeJSValue(_ value: Any?) -> Any {
        guard let value else { return NSNull() }
        if value is V2BrowserUndefinedSentinel {
            return [
                Self.v2BrowserEvalEnvelopeTypeKey: Self.v2BrowserEvalEnvelopeTypeUndefined,
                Self.v2BrowserEvalEnvelopeValueKey: NSNull()
            ]
        }
        if value is NSNull { return NSNull() }
        if let v = value as? String { return v }
        if let v = value as? NSNumber { return v }
        if let v = value as? Bool { return v }
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                out[k] = v2NormalizeJSValue(v)
            }
            return out
        }
        if let arr = value as? [Any] {
            return arr.map { v2NormalizeJSValue($0) }
        }
        return String(describing: value)
    }

    /// Run one WebKit evaluation from a socket worker. The invocation itself
    /// is submitted to main because WebKit is main-thread-bound, but the
    /// worker owns the wait and can therefore leave the main queue available
    /// for unrelated socket commands and UI work.
    nonisolated func v2RunJavaScriptOffMain(
        _ webView: WKWebView,
        script: String,
        timeout: TimeInterval = 5.0,
        preferAsync: Bool = false,
        contentWorld: WKContentWorld
    ) -> V2JavaScriptResult {
        guard Self.v2BrowserWebViewHasIssuedLoad(webView) else {
            return .failure(Self.v2BrowserNoDocumentMessage)
        }

        // This API is worker-only; WebKit starts and guards hop to main below.
        assert(!Thread.isMainThread, "Browser callback waits require a socket worker")

        let timeoutSeconds = max(0.01, timeout)
        let gate = V2BrowserAwaitGate()
        let outcome: (Any?, String?)? = v2AwaitCallback(timeout: timeoutSeconds) { finish in
            DispatchQueue.main.async {
                guard gate.begin() else { return }

                let complete: (Any?, String?) -> Void = { value, error in
                    guard gate.complete() else { return }
                    finish((value, error))
                }

                if preferAsync, #available(macOS 11.0, *) {
                    webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: contentWorld) { result in
                        switch result {
                        case .success(let value):
                            complete(value, nil)
                        case .failure(let error):
                            complete(nil, error.localizedDescription)
                        }
                    }
                } else {
                    webView.evaluateJavaScript(script) { value, error in
                        if let error {
                            complete(nil, error.localizedDescription)
                        } else {
                            complete(value, nil)
                        }
                    }
                }
            }
        }
        gate.cancel()

        guard let outcome else {
            return .failure("Timed out waiting for JavaScript result")
        }
        if let resultError = outcome.1 {
            return .failure(resultError)
        }
        return .success(outcome.0)
    }

    /// WKHTTPCookieStore callbacks are asynchronous, but WebKit still expects
    /// the store operation itself to be submitted from the main actor. The
    /// socket worker owns the wait so a slow store cannot hold main.
    nonisolated func v2BrowserCookieStoreAllOffMain(
        _ store: WKHTTPCookieStore,
        timeout: TimeInterval = 3.0
    ) -> [HTTPCookie]? {
        // This API is worker-only; WebKit starts and guards hop to main below.
        assert(!Thread.isMainThread, "Browser callback waits require a socket worker")

        let gate = V2BrowserAwaitGate()
        let result = v2AwaitCallback(timeout: timeout) { finish in
            DispatchQueue.main.async {
                guard gate.begin() else { return }
                store.getAllCookies { cookies in
                    guard gate.complete() else { return }
                    finish(cookies)
                }
            }
        }
        gate.cancel()
        return result
    }

    nonisolated func v2BrowserCookieStoreSetOffMain(
        _ store: WKHTTPCookieStore,
        cookie: HTTPCookie,
        timeout: TimeInterval = 3.0
    ) -> Bool {
        // This API is worker-only; WebKit starts and guards hop to main below.
        assert(!Thread.isMainThread, "Browser callback waits require a socket worker")

        let gate = V2BrowserAwaitGate()
        let result: Bool? = v2AwaitCallback(timeout: timeout) { finish in
            DispatchQueue.main.async {
                guard gate.begin() else { return }
                store.setCookie(cookie) {
                    guard gate.complete() else { return }
                    finish(true)
                }
            }
        }
        gate.cancel()
        return result == true
    }

    nonisolated func v2BrowserCookieStoreDeleteOffMain(
        _ store: WKHTTPCookieStore,
        cookie: HTTPCookie,
        timeout: TimeInterval = 3.0
    ) -> Bool {
        // This API is worker-only; WebKit starts and guards hop to main below.
        assert(!Thread.isMainThread, "Browser callback waits require a socket worker")

        let gate = V2BrowserAwaitGate()
        let result: Bool? = v2AwaitCallback(timeout: timeout) { finish in
            DispatchQueue.main.async {
                guard gate.begin() else { return }
                store.delete(cookie) {
                    guard gate.complete() else { return }
                    finish(true)
                }
            }
        }
        gate.cancel()
        return result == true
    }

    nonisolated func v2BrowserNavigateForStateLoadOffMain(
        _ browserPanel: BrowserPanel,
        url: URL,
        timeout: TimeInterval
    ) -> BrowserStateLoadNavigationResult {
        if Thread.isMainThread {
            return .failure("State-load navigation must run on a socket worker")
        }

        let gate = V2BrowserAwaitGate()
        let result: BrowserStateLoadNavigationResult? = v2AwaitCallback(timeout: timeout) { finish in
            DispatchQueue.main.async {
                guard gate.begin() else { return }
                browserPanel.navigateForStateLoad(to: url) { navigationResult in
                    guard gate.complete() else { return }
                    finish(navigationResult)
                }
            }
        }
        gate.cancel()
        return result ?? .failure("Timed out waiting for navigation to commit")
    }

    nonisolated func v2AwaitCallback<T>(
        timeout: TimeInterval,
        start: (@escaping (T) -> Void) -> Void
    ) -> T? {
        if Thread.isMainThread {
            // Non-browser terminal readiness retains this historical branch.
            // Browser callback APIs are worker-only and cannot dispatch here.
            return Self.v2AwaitCallbackPumpingMainRunLoop(timeout: timeout, start: start)
        }

        let semaphore = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result: T?
        start { value in
            lock.lock()
            result = value
            lock.unlock()
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + timeout) == .success else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return result
    }

    /// Build the JavaScript envelope used by browser worker calls. The frame selector is passed in rather than read here so
    /// the worker never touches the main-actor frame map.
    nonisolated func v2BrowserJavaScriptEnvelopeScript(
        script: String,
        frameSelector: String?,
        useEval: Bool
    ) -> String {
        let scriptLiteral = v2JSONLiteral(script)
        let framePrelude: String
        if let frameSelector {
            let selectorLiteral = v2JSONLiteral(frameSelector)
            framePrelude = """
            let __cmuxDoc = document;
            try {
              const __cmuxFrame = document.querySelector(\(selectorLiteral));
              if (__cmuxFrame && __cmuxFrame.contentDocument) {
                __cmuxDoc = __cmuxFrame.contentDocument;
              }
            } catch (_) {}
            """
        } else {
            framePrelude = "const __cmuxDoc = document;"
        }

        let executionBlock = useEval
            ? "const __r = eval(\(scriptLiteral));"
            : "const __r = \(script);"

        return """
        \(framePrelude)

        const __cmuxMaybeAwait = async (__r) => {
          if (__r !== null && (typeof __r === 'object' || typeof __r === 'function') && typeof __r.then === 'function') {
            return await __r;
          }
          return __r;
        };

        const __cmuxEvalInFrame = async function() {
          const document = __cmuxDoc;
          \(executionBlock)
          const __value = await __cmuxMaybeAwait(__r);
          return {
            __cmux_t: (typeof __value === 'undefined') ? 'undefined' : 'value',
            __cmux_v: __value
          };
        };

        return await __cmuxEvalInFrame();
        """
    }

    nonisolated func v2DecodeBrowserJavaScriptResult(_ rawResult: V2JavaScriptResult) -> V2JavaScriptResult {
        switch rawResult {
        case .failure:
            return rawResult
        case .success(let value):
            guard let dict = value as? [String: Any],
                  let type = dict[Self.v2BrowserEvalEnvelopeTypeKey] as? String else {
                return .success(value)
            }

            switch type {
            case Self.v2BrowserEvalEnvelopeTypeUndefined:
                return .success(V2BrowserUndefinedSentinel())
            case Self.v2BrowserEvalEnvelopeTypeValue:
                return .success(dict[Self.v2BrowserEvalEnvelopeValueKey])
            default:
                return .success(value)
            }
        }
    }

    nonisolated func v2RunBrowserJavaScriptOffMain(
        _ webView: WKWebView,
        frameSelector: String?,
        script: String,
        timeout: TimeInterval = 5.0,
        useEval: Bool = true
    ) -> V2JavaScriptResult {
        let asyncFunctionBody = v2BrowserJavaScriptEnvelopeScript(
            script: script,
            frameSelector: frameSelector,
            useEval: useEval
        )

        var rawResult: V2JavaScriptResult
        if #available(macOS 11.0, *) {
            rawResult = v2RunJavaScriptOffMain(
                webView,
                script: asyncFunctionBody,
                timeout: timeout,
                preferAsync: true,
                contentWorld: .page
            )
        } else {
            let evaluateFallback = """
            (async () => {
              \(asyncFunctionBody)
            })()
            """
            rawResult = v2RunJavaScriptOffMain(
                webView,
                script: evaluateFallback,
                timeout: timeout,
                contentWorld: .page
            )
        }

        if !useEval, case .failure(let pageMessage) = rawResult, #available(macOS 11.0, *) {
            let isolatedResult = v2RunJavaScriptOffMain(
                webView,
                script: asyncFunctionBody,
                timeout: timeout,
                preferAsync: true,
                contentWorld: .defaultClient
            )
            switch isolatedResult {
            case .success:
                rawResult = isolatedResult
            case .failure(let isolatedMessage):
                if isolatedMessage != pageMessage {
                    rawResult = .failure("\(pageMessage) (isolated-world retry: \(isolatedMessage))")
                }
            }
        }

        return v2DecodeBrowserJavaScriptResult(rawResult)
    }

    /// The main-thread branch of `v2AwaitCallback`, extracted so it can be
    /// exercised directly by tests without standing up a `TabManager`.
    /// Must be called on the main thread.
    nonisolated static func v2AwaitCallbackPumpingMainRunLoop<T>(
        timeout: TimeInterval,
        start: (@escaping (T) -> Void) -> Void
    ) -> T? {
        // C11-165 COR-3: pump the main run loop in short slices instead of
        // one CFRunLoopRun stopped via CFRunLoopStop. Concurrent browser
        // commands nest this call, and CFRunLoopStop only stops the
        // *innermost* run loop — so an outer invocation's stop was swallowed
        // and its socket thread wedged permanently (audit P0.4). Slicing
        // lets each nested invocation observe its OWN `resolved` flag and
        // deadline and unwind independently.
        //
        // C11-209 — WHAT THIS PUMP CAN AND CANNOT DELIVER. An earlier
        // version of this comment claimed the loop "still pumps events
        // (WebKit completion callbacks, rendering, main-queue blocks), so
        // main is not frozen." The last of those three is false, and the
        // conclusion with it. Measured in `tools/await-wedge-repro/`:
        //
        //   • Run-loop sources DO land here. That is how WebKit delivers
        //     `evaluateJavaScript` completions, which is why this path
        //     works for a live page (0.05s in the harness) and why the
        //     await runs on main at all — WebKit requires it.
        //   • Main-DISPATCH-QUEUE blocks NEVER land here. This pump runs
        //     inside an in-progress `_dispatch_main_queue_drain` (socket
        //     commands arrive via `v2MainSync` → `DispatchQueue.main.sync`)
        //     and libdispatch will not re-enter a drain already on the
        //     stack. So `DispatchQueue.main.async/asyncAfter`, a
        //     `DispatchSource` with `queue: .main`, and
        //     `NotificationCenter` with `queue: .main` (OperationQueue.main)
        //     are all structurally undeliverable while this loop runs.
        //   • Nothing is delivered at all for a WKWebView that has never
        //     been asked to load: no web process exists, so the completion
        //     handler is never invoked. Callers guard for this up front —
        //     see `v2BrowserNoDocumentMessage`.
        //
        // While this loop runs, main IS frozen: every other `v2MainSync`
        // socket command and the whole UI wait behind it. A non-delivering
        // callback also busy-spins it (~500k slices/second, since each
        // `CFRunLoopRunInMode` returns immediately when an undrainable
        // main-queue block is pending), so the cost is a held main thread
        // AND a saturated core for the full timeout. Production incident
        // 2026-08-12: 25+ minutes. See `docs/c11-browser-await-main-wedge.md`.
        //
        // The consequence for anything added to this path later: deliver
        // your callback through a run-loop source, or from off the main
        // thread (supported below — `finish` is lock-guarded and wakes the
        // run loop), but never through the main dispatch queue.
        let lock = NSLock()
        nonisolated(unsafe) var resolved = false
        nonisolated(unsafe) var result: T?

        let isResolved: () -> Bool = {
            lock.lock()
            defer { lock.unlock() }
            return resolved
        }

        let finish: (T) -> Void = { value in
            lock.lock()
            if resolved {
                lock.unlock()
                return
            }
            resolved = true
            result = value
            lock.unlock()
            // Off-main delivery would otherwise sit unnoticed until the
            // current 50ms slice expires; wake main so the loop re-checks
            // immediately. Harmless when already on main.
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }

        start(finish)
        guard !isResolved() else {
            lock.lock()
            defer { lock.unlock() }
            return result
        }

        // Monotonic deadline (systemUptime, mach-based) so an NTP/clock
        // change during the await can't distort the timeout. Each slice
        // blocks the full 50ms draining sources (returnAfterSourceHandled:
        // false) rather than returning after one source — otherwise steady
        // main-thread source traffic (WebKit render callbacks, timers) would
        // busy-spin the loop for the whole timeout window.
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !isResolved() && ProcessInfo.processInfo.systemUptime < deadline {
            CFRunLoopRunInMode(.defaultMode, 0.05, false)
        }
        lock.lock()
        defer { lock.unlock() }
        return resolved ? result : nil
    }

    nonisolated func v2BrowserWaitScript(conditionScript: String, timeoutMs: Int) -> String {
        """
        (() => {
          const __cmuxEvaluate = () => {
            try {
              return !!(\(conditionScript));
            } catch (_) {
              return false;
            }
          };

          if (__cmuxEvaluate()) {
            return true;
          }

          return new Promise((resolve) => {
            let finished = false;
            let observer = null;
            const cleanups = [];
            const finish = (value) => {
              if (finished) return;
              finished = true;
              if (observer) observer.disconnect();
              for (const cleanup of cleanups) {
                try { cleanup(); } catch (_) {}
              }
              resolve(value);
            };
            const recheck = () => {
              if (__cmuxEvaluate()) {
                finish(true);
              }
            };
            const addListener = (target, eventName, options) => {
              if (!target || typeof target.addEventListener !== 'function') return;
              const handler = () => recheck();
              target.addEventListener(eventName, handler, options);
              cleanups.push(() => target.removeEventListener(eventName, handler, options));
            };

            try {
              observer = new MutationObserver(() => recheck());
              observer.observe(document.documentElement || document, {
                childList: true,
                subtree: true,
                attributes: true,
                characterData: true
              });
            } catch (_) {}

            addListener(document, 'readystatechange', true);
            addListener(window, 'load', true);
            addListener(window, 'pageshow', true);
            addListener(window, 'hashchange', true);
            addListener(window, 'popstate', true);

            const timeoutId = window.setTimeout(() => {
              finish(false);
            }, \(timeoutMs));
            cleanups.push(() => window.clearTimeout(timeoutId));
            recheck();
          });
        })()
        """
    }

    nonisolated func v2WaitForBrowserConditionOffMain(
        _ webView: WKWebView,
        frameSelector: String?,
        conditionScript: String,
        timeoutMs: Int
    ) -> Bool {
        let timeout = Double(timeoutMs) / 1000.0
        switch v2RunBrowserJavaScriptOffMain(
            webView,
            frameSelector: frameSelector,
            script: v2BrowserWaitScript(conditionScript: conditionScript, timeoutMs: timeoutMs),
            timeout: timeout + 1.0,
            useEval: false
        ) {
        case .success(let value):
            return (value as? Bool) == true
        case .failure:
            return false
        }
    }

    /// C11-209: structured refusal for a JS command against a surface whose web
    /// view has never issued a load. Returns nil when the surface is fine.
    ///
    /// The message branches on whether a URL was ever asked for. A never-touched
    /// new-tab surface wants "navigate first"; a surface whose navigation was
    /// *withheld* (insecure-HTTP prompt pending, remote proxy unresolved,
    /// hibernated) has a URL already and needs to be told that instead, or the
    /// agent re-issues the same navigate in a loop.
    func v2BrowserNoDocumentResultIfNeeded(
        browserPanel: BrowserPanel,
        surfaceId: UUID
    ) -> V2CallResult? {
        guard !Self.v2BrowserWebViewHasIssuedLoad(browserPanel.webView) else { return nil }
        let currentURL = browserPanel.currentURL?.absoluteString
        let message = currentURL.map { Self.v2BrowserNavigationWithheldMessage(url: $0) }
            ?? Self.v2BrowserNoDocumentMessage
        return .err(
            code: "no_document",
            message: message,
            data: [
                "surface_id": surfaceId.uuidString,
                "current_url": v2OrNull(currentURL),
                "lifecycle_state": browserPanel.lifecycleState.rawValue
            ]
        )
    }

    nonisolated func v2BrowserSelector(_ params: [String: Any]) -> String? {
        v2String(params, "selector")
            ?? v2String(params, "sel")
            ?? v2String(params, "element_ref")
            ?? v2String(params, "ref")
    }

    func v2BrowserNotSupported(_ method: String, details: String) -> V2CallResult {
        .err(code: "not_supported", message: "\(method) is not supported on WKWebView", data: ["details": details])
    }

    func v2BrowserAllocateElementRef(surfaceId: UUID, selector: String) -> String {
        let ref = "@e\(v2BrowserNextElementOrdinal)"
        v2BrowserNextElementOrdinal += 1
        v2BrowserElementRefs[ref] = V2BrowserElementRefEntry(surfaceId: surfaceId, selector: selector)
        return ref
    }

    func v2BrowserResolveSelector(_ rawSelector: String, surfaceId: UUID) -> String? {
        let trimmed = rawSelector.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let refKey: String? = {
            if trimmed.hasPrefix("@e") { return trimmed }
            if trimmed.hasPrefix("e"), Int(trimmed.dropFirst()) != nil { return "@\(trimmed)" }
            return nil
        }()

        if let refKey {
            guard let entry = v2BrowserElementRefs[refKey], entry.surfaceId == surfaceId else { return nil }
            return entry.selector
        }
        return trimmed
    }

    func v2BrowserCurrentFrameSelector(surfaceId: UUID) -> String? {
        v2BrowserFrameSelectorBySurface[surfaceId]
    }

    nonisolated func v2SetBrowserFrameSelectorOffMain(surfaceId: UUID, selector: String?) -> Bool {
        v2BrowserMainHop {
            if let selector {
                self.v2BrowserFrameSelectorBySurface[surfaceId] = selector
            } else {
                self.v2BrowserFrameSelectorBySurface.removeValue(forKey: surfaceId)
            }
            return true
        } ?? false
    }

    func v2BrowserRecordUnsupportedRequest(surfaceId: UUID, request: [String: Any]) {
        var logs = v2BrowserUnsupportedNetworkRequestsBySurface[surfaceId] ?? []
        logs.append(request)
        if logs.count > 256 {
            logs.removeFirst(logs.count - 256)
        }
        v2BrowserUnsupportedNetworkRequestsBySurface[surfaceId] = logs
    }

    func v2BrowserPendingDialogs(surfaceId: UUID) -> [[String: Any]] {
        let queue = v2BrowserDialogQueueBySurface[surfaceId] ?? []
        return queue.enumerated().map { index, d in
            [
                "index": index,
                "type": d.type,
                "message": d.message,
                "default_text": v2OrNull(d.defaultText)
            ]
        }
    }

    func v2BrowserPopDialog(surfaceId: UUID) -> V2BrowserPendingDialog? {
        var queue = v2BrowserDialogQueueBySurface[surfaceId] ?? []
        guard !queue.isEmpty else { return nil }
        let first = queue.removeFirst()
        v2BrowserDialogQueueBySurface[surfaceId] = queue
        return first
    }

    nonisolated func v2BrowserOpenSplit(params: [String: Any]) -> V2CallResult {
        let context = SocketCommandContext.current
        guard let result = v2BrowserMainHop({
            self.withSocketCommandPolicy(commandKey: "browser.open_split", isV2: true) {
                self.v2RefreshKnownRefs()
                guard self.v2Bool(params, "operator_only") == true else { return self.v2BrowserOpenSplitOnMain(params: params) }
                // C11-754: the owner is the panel the request came from, by hc's
                // own proof. A caller that only names another panel, or a
                // terminal name any client can report, could re-point its page.
                guard let context, context.relayMachine == nil, let caller = context.callerPanelId,
                      AppDelegate.shared?.workspaceContainingPanel(panelId: caller) != nil,
                      let key = HCProcessAdmission.shared.panelIdentity(caller)?.key ?? context.hcInventory?.panelBindings[caller],
                      let terminal = context.verifiedHCTerminal,
                      MailboxCaptainCaller.verify(panel: caller, key: key, peerPID: context.callerPID,
                                                  inventory: context.hcInventory, admitted: terminal) else {
                    return .err(code: "no_caller", message: String(localized: "browser.operatorOnly.noCaller",
                        defaultValue: "run c11 browser open --operator-only inside the c11 panel it is for"), data: nil)
                }
                // C11-761: and, while a program holds the page, from that program.
                var hold: OperatorOnlyHold?
                if params["page_handle"] != nil {
                    hold = OperatorOnlyHold.holder(for: terminal).flatMap {
                        OperatorOnlyHold(handle: params["page_handle"] as? String ?? "", holder: $0)
                    }
                    guard hold != nil else {
                        return .err(code: "invalid_params", message: String(localized: "browser.operatorOnly.badHandle",
                            defaultValue: "--handle-stdin needs a random handle on standard input: 32 to 128 letters, digits, - or _"), data: nil)
                    }
                }
                guard OperatorOnlyBrowsers.shared.admits(owner: caller, hold: hold) else {
                    return .err(code: OperatorOnlyHold.errorCode, message: OperatorOnlyHold.refusalMessage, data: nil)
                }
                if self.v2Bool(params, "hold_only") == true { return .ok(["opened": "none"]) }
                if self.v2Bool(params, "close") == true {
                    OperatorOnlyBrowsers.shared.panels(of: caller).forEach(OperatorOnlyBrowsers.close)
                    return .ok(["opened": "none"])
                }
                return self.v2BrowserOpenSplitOnMain(params: params, operatorOnlyOwner: caller)
            }
        }) else {
            return v2BrowserMainHopTimeoutResult()
        }
        return result
    }

    func v2BrowserOpenSplitOnMain(params: [String: Any], operatorOnlyOwner: UUID? = nil) -> V2CallResult {
        if let url = v2String(params, "url"), PanelLinkTarget.isLink(url) {
            PanelLinkActivation.log(target: url, origin: "socket", activation: "refused", result: "direct_load_refused")
            return .err(code: "operator_activation_required", message: PanelLinkNotice.activation.text, data: nil)
        }
        if let rejection = v2RejectUnresolvedTargetRefs(params) { return rejection }
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        let allowInsecureHTTP = v2Bool(params, "allow_insecure_http") ?? false
        // C11-754: an address with a secret in it. It is loaded once the panel
        // exists, and no reply or error here repeats it.
        var privateURL: BrowserPrivateURL?
        if v2Bool(params, "private_url") == true {
            guard let address = v2String(params, "url").flatMap(BrowserPrivateURL.init) else {
                return .err(code: "invalid_params", message: String(localized: "browser.privateURL.invalid",
                    defaultValue: "--url-stdin needs one http or https URL on standard input"), data: nil)
            }
            guard !browserShouldBlockInsecureHTTPURL(address.url) else {
                return .err(code: "insecure_http_blocked", message: String(localized: "browser.privateURL.insecure",
                    defaultValue: "c11 does not send a private address over plain HTTP to another machine"), data: nil)
            }
            privateURL = address
        }
        let localStorage = params["local_storage"] as? [String: String] ?? [:]
        var operatorOnly: OperatorOnlyBrowser?
        if let owner = operatorOnlyOwner {
            guard let address = privateURL else {
                return .err(code: "invalid_params", message: String(localized: "browser.operatorOnly.needsStdin",
                    defaultValue: "--operator-only needs --url-stdin"), data: nil)
            }
            if let open = OperatorOnlyBrowsers.shared.live(owner: owner) {
                if open.panel.lifecycleState == .hibernated { open.panel.setHibernated(false) }
                open.panel.loadPrivately(address, localStorage: localStorage)
                if v2Bool(params, "if_open") != true { open.workspace.showInArea(open.panel.id) }
                return .ok(operatorOnlyPayload(open.panel, workspace: open.workspace, manager: open.manager))
            }
            if v2Bool(params, "if_open") == true { return .ok(["opened": "none"]) }
            let identity = OperatorOnlyBrowser(owner: owner, origin: address.origin)
            OperatorOnlyBrowser.removeStrayStores(opening: identity)
            operatorOnly = identity
        }
        let url = privateURL == nil ? v2String(params, "url").flatMap { URL(string: $0) } : nil
        let respectExternalOpenRules = v2Bool(params, "respect_external_open_rules") ?? false
        let insecureHTTPConsentHost: String? = {
            guard allowInsecureHTTP, let url, url.scheme?.lowercased() == "http" else { return nil }
            return BrowserInsecureHTTPSettings.normalizeHost(url.host ?? "")
        }()

        var result: V2CallResult = .err(code: "internal_error", message: "Failed to create browser", data: nil)
        v2MainSync {
            var resolvedWorkspaceManager = workspaceManager
            var areaWorkspace: Workspace?
            if v2HasNonNullParam(params, "pane_id") {
                guard let paneUUID = v2UUID(params, "pane_id"),
                      let located = AppDelegate.shared?.locatePane(paneId: paneUUID) else {
                    result = .err(code: "not_found", message: "Area not found", data: nil)
                    return
                }
                areaWorkspace = located.workspace
                resolvedWorkspaceManager = located.workspaceManager
            }
            // C11-754: beside its owner, wherever that panel is now.
            let ownerPlace = operatorOnly.flatMap { AppDelegate.shared?.workspaceContainingPanel(panelId: $0.owner) }
            if let ownerPlace { resolvedWorkspaceManager = ownerPlace.workspaceManager }
            guard let ws = areaWorkspace ?? ownerPlace?.workspace
                ?? v2ResolveWorkspace(params: params, workspaceManager: resolvedWorkspaceManager) else {
                result = .err(code: "not_found", message: "Workspace not found", data: nil)
                return
            }
            let explicitPane = v2UUID(params, "pane_id").flatMap { paneUUID in
                ws.bonsplitController.allPaneIds.first { $0.id == paneUUID }
            }

            var preferredProfileID: UUID?
            var sticksAsPreferred = true
            switch v2ResolveBrowserProfileParam(params: params) {
            case .none:
                break
            case .error(let error):
                result = error
                return
            case .profile(let profile):
                guard !ws.isRemoteWorkspace else {
                    result = .err(
                        code: "invalid_params",
                        message: String(localized: "browser.profile.error.remoteUnsupported", defaultValue: "Browser profiles are not supported in remote workspaces"),
                        data: nil
                    )
                    return
                }
                guard !BrowserProfileStore.shared.isReserved(profile.id) else {
                    result = v2BrowserProfileError(.busy)
                    return
                }
                preferredProfileID = profile.id
                sticksAsPreferred = false
            }
            if let url,
               respectExternalOpenRules,
               BrowserLinkOpenSettings.shouldOpenExternally(url) {
                // C11-724: a socket caller's link opens in the default
                // browser behind the operator's front app.
                guard BrowserExternalOpenGate.systemOpenInBackground(url) else {
                    result = .err(
                        code: "external_open_failed",
                        message: "Failed to open URL externally",
                        data: ["url": url.absoluteString]
                    )
                    return
                }
                let windowId = v2ResolveWindowId(workspaceManager: resolvedWorkspaceManager)
                result = .ok([
                    "window_id": v2OrNull(windowId?.uuidString),
                    "window_ref": v2Ref(kind: .window, uuid: windowId),
                    "workspace_id": ws.id.uuidString,
                    "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                    "pane_id": v2OrNull(nil),
                    "pane_ref": v2Ref(kind: .pane, uuid: nil),
                    "surface_id": v2OrNull(nil),
                    "surface_ref": v2Ref(kind: .surface, uuid: nil),
                    "created_split": false,
                    "placement_strategy": "external",
                    "opened_externally": true,
                    "url": url.absoluteString
                ])
                return
            }
            v2MaybeFocusWindow(for: resolvedWorkspaceManager)
            v2MaybeSelectWorkspace(resolvedWorkspaceManager, workspace: ws)

            let explicitSourceId = operatorOnly?.owner ?? v2UUID(params, "surface_id")
            if let explicitSourceId, ws.panels[explicitSourceId] == nil {
                result = .err(code: "not_found", message: "Source panel not found", data: ["surface_id": explicitSourceId.uuidString])
                return
            }
            let callerPanelId = v2UUID(params, "caller_panel_id").flatMap { ws.panels[$0] != nil ? $0 : nil }
            let sourceSurfaceId = explicitSourceId ?? callerPanelId
            let sourcePaneUUID = sourceSurfaceId.flatMap { ws.paneId(forPanelId: $0)?.id }

            var createdSplit = false
            var placementStrategy = "existing_area"
            var warningText: String?
            let createdPanel: BrowserPanel? = PanelLineage.shared.withCreator(v2UUID(params, "caller_panel_id")) {
                @MainActor func addPanel(in pane: PaneID) -> BrowserPanel? {
                    ws.newBrowserSurface(
                        inPane: pane, url: url, focus: v2FocusAllowed(),
                        preferredProfileID: preferredProfileID,
                        sticksAsPreferred: sticksAsPreferred && operatorOnly == nil,
                        bypassInsecureHTTPHostOnce: insecureHTTPConsentHost,
                        operatorOnly: operatorOnly
                    )
                }
                if let explicitPane {
                    placementStrategy = "explicit_area"
                    return addPanel(in: explicitPane)
                }
                guard let sourceSurfaceId else {
                    // Cross-workspace and callerless opens never split the focused area.
                    guard let pane = ws.bonsplitController.allPaneIds.first(where: { ws.isViewOnlyPane($0) })
                        ?? ws.bonsplitController.focusedPaneId else { return nil }
                    return addPanel(in: pane)
                }
                if let pane = ws.preferredBrowserOpenPane(fromPanelId: sourceSurfaceId) {
                    placementStrategy = "reuse_browser_area"
                    return addPanel(in: pane)
                }
                switch planSizeAwareSplit(ws: ws, sourcePanelId: sourceSurfaceId, requested: .right, newIsTerminal: false, force: false) {
                case .split(let direction, _, let warning):
                    createdSplit = true
                    placementStrategy = "split"
                    warningText = warning
                    return ws.newBrowserSplit(
                        from: sourceSurfaceId, orientation: direction.orientation,
                        insertFirst: direction.insertFirst, url: url,
                        preferredProfileID: preferredProfileID,
                        sticksAsPreferred: sticksAsPreferred && operatorOnly == nil,
                        focus: v2FocusAllowed(),
                        bypassInsecureHTTPHostOnce: insecureHTTPConsentHost,
                        operatorOnly: operatorOnly
                    )
                case .panel, .refuse:
                    // No view area exists (it would have been joined above) and no room to split.
                    placementStrategy = "panel_in_area"
                    guard let pane = ws.paneId(forPanelId: sourceSurfaceId) else { return nil }
                    warningText = "no room to split beside the source panel; opened as a panel in an existing area"
                    return addPanel(in: pane)
                }
            }

            guard let browserPanelId = createdPanel?.id else {
                result = .err(code: "internal_error", message: "Failed to create browser", data: nil)
                return
            }
            if let privateURL { createdPanel?.loadPrivately(privateURL, localStorage: localStorage) }

            if let sourceSurfaceId, explicitPane == nil {
                ws.browserPanelAnchors = ws.browserPanelAnchors.filter { ws.panels[$0.key] != nil }
                ws.browserPanelAnchors[browserPanelId] = sourceSurfaceId
            }
            let targetPaneUUID = ws.paneId(forPanelId: browserPanelId)?.id
            let windowId = v2ResolveWindowId(workspaceManager: resolvedWorkspaceManager)
            var payload: [String: Any] = [
                "window_id": v2OrNull(windowId?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: windowId),
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "pane_id": v2OrNull(targetPaneUUID?.uuidString),
                "pane_ref": v2Ref(kind: .pane, uuid: targetPaneUUID),
                "surface_id": browserPanelId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: browserPanelId),
                "source_surface_id": v2OrNull(sourceSurfaceId?.uuidString),
                "source_surface_ref": v2Ref(kind: .surface, uuid: sourceSurfaceId),
                "source_pane_id": v2OrNull(sourcePaneUUID?.uuidString),
                "source_pane_ref": v2Ref(kind: .pane, uuid: sourcePaneUUID),
                "target_pane_id": v2OrNull(targetPaneUUID?.uuidString),
                "target_pane_ref": v2Ref(kind: .pane, uuid: targetPaneUUID),
                "profile_id": createdPanel?.profileID.uuidString ?? NSNull(),
                "created_split": createdSplit,
                "placement_strategy": placementStrategy
            ]
            if let warningText { payload["size_warning"] = warningText }
            if operatorOnly != nil { payload["opened"] = "new" }
            // This verb's promise is "a browser surface exists", and it does
            // even when the initial navigation was refused. Report the refusal
            // in the payload rather than as an error, so the caller keeps the
            // surface/pane refs it needs to retry with `allow_insecure_http`
            // or to close the surface.
            if let insecureHTTP = browserInsecureHTTPPayload(for: createdPanel?.lastNavigationDisposition) {
                payload["insecure_http"] = insecureHTTP
            }
            result = .ok(payload)
        }
        return result
    }

    private func operatorOnlyPayload(_ panel: BrowserPanel, workspace: Workspace, manager: WorkspaceManager) -> [String: Any] {
        let area = workspace.paneId(forPanelId: panel.id)?.id
        let window = v2ResolveWindowId(workspaceManager: manager)
        return [
            "opened": "existing",
            "window_id": v2OrNull(window?.uuidString),
            "window_ref": v2Ref(kind: .window, uuid: window),
            "workspace_id": workspace.id.uuidString,
            "workspace_ref": v2Ref(kind: .workspace, uuid: workspace.id),
            "pane_id": v2OrNull(area?.uuidString),
            "pane_ref": v2Ref(kind: .pane, uuid: area),
            "surface_id": panel.id.uuidString,
            "surface_ref": v2Ref(kind: .surface, uuid: panel.id),
            "placement_strategy": "existing_panel",
        ]
    }

    nonisolated func v2BrowserNavigate(params: [String: Any]) -> V2CallResult {
        guard let result = v2BrowserMainHop({
            self.withSocketCommandPolicy(commandKey: "browser.navigate", isV2: true) {
                self.v2RefreshKnownRefs()
                return self.v2BrowserNavigateOnMain(params: params)
            }
        }) else {
            return v2BrowserMainHopTimeoutResult()
        }
        guard case .ok(let value) = result, var payload = value as? [String: Any],
              let rawId = payload["surface_id"] as? String, let surfaceId = UUID(uuidString: rawId) else { return result }
        v2BrowserAppendPostSnapshot(params: params, surfaceId: surfaceId, payload: &payload)
        return .ok(payload)
    }

    func v2BrowserNavigateOnMain(params: [String: Any]) -> V2CallResult {
        if let url = v2String(params, "url"), PanelLinkTarget.isLink(url) {
            PanelLinkActivation.log(target: url, origin: "socket", activation: "refused", result: "direct_load_refused")
            return .err(code: "operator_activation_required", message: PanelLinkNotice.activation.text, data: nil)
        }
        guard let workspaceManager = v2ResolveWorkspaceManager(params: params) else {
            return .err(code: "unavailable", message: "TabManager not available", data: nil)
        }
        guard let surfaceId = v2UUID(params, "surface_id") else {
            return .err(code: "invalid_params", message: "Missing or invalid panel_id", data: nil)
        }
        guard let url = v2String(params, "url") else {
            return .err(code: "invalid_params", message: "Missing url", data: nil)
        }

        let allowInsecureHTTP = v2Bool(params, "allow_insecure_http") ?? false

        var result: V2CallResult = .err(code: "not_found", message: "Panel not found or not a browser", data: ["surface_id": surfaceId.uuidString])
        v2MainSync {
            guard let ws = v2ResolveWorkspace(params: params, workspaceManager: workspaceManager),
                  let browserPanel = ws.browserPanel(for: surfaceId) else { return }
            if let refusal = Self.automationRefusal(browserPanel) { result = refusal; return }
            let disposition = browserPanel.navigateSmart(url, allowInsecureHTTP: allowInsecureHTTP)
            if case .blocked(let host, let reason) = disposition {
                let failure = browserInsecureHTTPBlockedError(
                    host: host,
                    urlString: url,
                    reason: reason
                )
                var data = failure.data
                data["surface_id"] = surfaceId.uuidString
                data["surface_ref"] = v2Ref(kind: .surface, uuid: surfaceId)
                result = .err(code: failure.code, message: failure.message, data: data)
                return
            }
            var payload: [String: Any] = [
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                "window_id": v2OrNull(v2ResolveWindowId(workspaceManager: workspaceManager)?.uuidString),
                "window_ref": v2Ref(kind: .window, uuid: v2ResolveWindowId(workspaceManager: workspaceManager))
            ]
            if let insecureHTTP = browserInsecureHTTPPayload(for: disposition) {
                payload["insecure_http"] = insecureHTTP
            }
            result = .ok(payload)
        }
        return result
    }

    nonisolated func v2BrowserBack(params: [String: Any]) -> V2CallResult {
        return v2BrowserNavSimple(params: params, action: "back")
    }

    nonisolated func v2BrowserForward(params: [String: Any]) -> V2CallResult {
        return v2BrowserNavSimple(params: params, action: "forward")
    }

    nonisolated func v2BrowserReload(params: [String: Any]) -> V2CallResult {
        return v2BrowserNavSimple(params: params, action: "reload")
    }

    nonisolated func v2BrowserNotFoundDiagnostics(
        target: V2BrowserOffMainTarget,
        selector: String
    ) -> [String: Any] {
        let selectorLiteral = v2JSONLiteral(selector)
        let script = """
        (() => {
          const __selector = \(selectorLiteral);
          const __normalize = (s) => String(s || '').replace(/\\s+/g, ' ').trim();
          const __isVisible = (el) => {
            try {
              if (!el) return false;
              const style = getComputedStyle(el);
              const rect = el.getBoundingClientRect();
              if (!style || !rect) return false;
              if (rect.width <= 0 || rect.height <= 0) return false;
              if (style.display === 'none' || style.visibility === 'hidden') return false;
              if (parseFloat(style.opacity || '1') <= 0.01) return false;
              return true;
            } catch (_) {
              return false;
            }
          };
          const __describe = (el) => {
            const tag = String(el.tagName || '').toLowerCase();
            const id = __normalize(el.id || '');
            const klass = __normalize(el.className || '').split(/\\s+/).filter(Boolean).slice(0, 2).join('.');
            let out = tag || 'element';
            if (id) out += '#' + id;
            if (klass) out += '.' + klass;
            return out;
          };
          try {
            const __nodes = Array.from(document.querySelectorAll(__selector));
            const __visible = __nodes.filter(__isVisible);
            const __sample = __nodes.slice(0, 6).map((el, idx) => ({
              index: idx,
              descriptor: __describe(el),
              role: __normalize(el.getAttribute('role') || ''),
              visible: __isVisible(el),
              text: __normalize(el.innerText || el.textContent || '').slice(0, 120)
            }));
            const __snapshotExcerpt = __sample.map((row) => {
              const suffix = row.text ? ` \"${row.text}\"` : '';
              return `- ${row.descriptor}${suffix}`;
            }).join('\\n');
            return {
              ok: true,
              selector: __selector,
              count: __nodes.length,
              visible_count: __visible.length,
              sample: __sample,
              snapshot_excerpt: __snapshotExcerpt,
              title: __normalize(document.title || ''),
              url: String(location.href || ''),
              body_excerpt: document.body ? __normalize(document.body.innerText || '').slice(0, 400) : ''
            };
          } catch (err) {
            return {
              ok: false,
              selector: __selector,
              error: 'invalid_selector',
              details: String((err && err.message) || err || '')
            };
          }
        })()
        """

        switch v2RunBrowserJavaScriptOffMain(target.webView, frameSelector: target.frameSelector, script: script, timeout: 4.0) {
        case .failure(let message):
            return [
                "selector": selector,
                "diagnostics_error": message
            ]
        case .success(let value):
            guard let dict = value as? [String: Any] else {
                return ["selector": selector]
            }
            var out: [String: Any] = ["selector": selector]
            if let count = dict["count"] { out["match_count"] = count }
            if let visibleCount = dict["visible_count"] { out["visible_match_count"] = visibleCount }
            if let sample = dict["sample"] { out["sample"] = v2NormalizeJSValue(sample) }
            if let excerpt = dict["snapshot_excerpt"] { out["snapshot_excerpt"] = excerpt }
            if let body = dict["body_excerpt"] { out["body_excerpt"] = body }
            if let title = dict["title"] { out["title"] = title }
            if let url = dict["url"] { out["url"] = url }
            if let err = dict["error"] { out["diagnostics_code"] = err }
            if let details = dict["details"] { out["diagnostics_details"] = details }
            return out
        }
    }

    nonisolated func v2BrowserElementNotFoundResult(
        actionName: String,
        selector: String,
        attempts: Int,
        target: V2BrowserOffMainTarget
    ) -> V2CallResult {
        var data = v2BrowserNotFoundDiagnostics(target: target, selector: selector)
        data["action"] = actionName
        data["retry_attempts"] = attempts
        data["hint"] = "Run 'browser snapshot' to refresh refs, then retry with a more specific selector."

        let count = (data["match_count"] as? Int) ?? (data["match_count"] as? NSNumber)?.intValue ?? 0
        let visibleCount = (data["visible_match_count"] as? Int) ?? (data["visible_match_count"] as? NSNumber)?.intValue ?? 0

        let message: String
        if count > 0 && visibleCount == 0 {
            message = "Element \"\(selector)\" is present but not visible."
        } else if count > 1 {
            message = "Selector \"\(selector)\" matched multiple elements."
        } else {
            message = "Element \"\(selector)\" not found or not visible. Run 'browser snapshot' to see current page elements."
        }

        return .err(code: "not_found", message: message, data: data)
    }

    nonisolated func v2BrowserAppendPostSnapshot(
        params: [String: Any],
        surfaceId: UUID,
        payload: inout [String: Any]
    ) {
        guard v2Bool(params, "snapshot_after") ?? false else { return }

        var snapshotParams: [String: Any] = [:]
        for key in ["window_id", "window_ref", "workspace_id", "workspace_ref"] {
            snapshotParams[key] = params[key]
        }
        snapshotParams["workspace_id"] = payload["workspace_id"]
        snapshotParams.merge([
            "surface_id": surfaceId.uuidString,
            "tab_id": surfaceId.uuidString,
            "interactive": v2Bool(params, "snapshot_interactive") ?? true,
            "cursor": v2Bool(params, "snapshot_cursor") ?? false,
            "compact": v2Bool(params, "snapshot_compact") ?? true,
            "max_depth": max(0, v2Int(params, "snapshot_max_depth") ?? 10)
        ]) { _, newValue in newValue }
        if let selector = v2String(params, "snapshot_selector"),
           !selector.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            snapshotParams["selector"] = selector
        }

        switch v2BrowserSnapshot(params: snapshotParams) {
        case .ok(let snapshotAny):
            guard let snapshot = snapshotAny as? [String: Any] else {
                payload["post_action_snapshot_error"] = [
                    "code": "internal_error",
                    "message": "Invalid snapshot payload"
                ]
                return
            }
            if let value = snapshot["snapshot"] {
                payload["post_action_snapshot"] = value
            }
            if let value = snapshot["refs"] {
                payload["post_action_refs"] = value
            }
            if let value = snapshot["title"] {
                payload["post_action_title"] = value
            }
            if let value = snapshot["url"] {
                payload["post_action_url"] = value
            }
        case .err(code: let code, message: let message, data: let data):
            var err: [String: Any] = [
                "code": code,
                "message": message,
            ]
            err["data"] = v2OrNull(data)
            payload["post_action_snapshot_error"] = err
        }
    }

    nonisolated func v2BrowserSelectorAction(
        params: [String: Any],
        actionName: String,
        activates: Bool = false,
        scriptBuilder: (_ selectorLiteral: String) -> String
    ) -> V2CallResult {
        guard let selectorRaw = v2BrowserSelector(params) else {
            return .err(code: "invalid_params", message: "Missing selector", data: nil)
        }

        return v2BrowserWithWorkerPanel(params: params, requireDocument: true, selectorRaw: selectorRaw,
                                        activates: activates) { target in
            let surfaceId = target.surfaceId
            guard let selector = target.resolvedSelector else {
                return .err(code: "not_found", message: "Element reference not found", data: ["selector": selectorRaw])
            }
            let script = scriptBuilder(v2JSONLiteral(selector))
            let retryAttempts = max(1, v2Int(params, "retry_attempts") ?? 3)
            let selectorCondition = "document.querySelector(\(v2JSONLiteral(selector))) !== null"

            for attempt in 1...retryAttempts {
                switch v2RunBrowserJavaScriptOffMain(target.webView, frameSelector: target.frameSelector, script: script, useEval: false) {
                case .failure(let message):
                    return .err(code: "js_error", message: message, data: ["action": actionName, "selector": selector])
                case .success(let value):
                    if let dict = value as? [String: Any],
                       let ok = dict["ok"] as? Bool,
                       ok {
                        var payload: [String: Any] = [
                            "workspace_id": target.workspaceId.uuidString,
                            "surface_id": surfaceId.uuidString,
                            "action": actionName,
                            "attempts": attempt
                        ]
                        payload["workspace_ref"] = target.responseEnvelope["workspace_ref"] ?? NSNull()
                        payload["surface_ref"] = target.responseEnvelope["surface_ref"] ?? NSNull()
                        if let resultValue = dict["value"] {
                            payload["value"] = v2NormalizeJSValue(resultValue)
                        }
                        v2BrowserAppendPostSnapshot(params: params, surfaceId: surfaceId, payload: &payload)
                        return .ok(payload)
                    }

                    let errorText = (value as? [String: Any])?["error"] as? String
                    if errorText == "not_found", attempt < retryAttempts {
                        let waitTimeoutMs = max(80, (retryAttempts - attempt) * 80)
                        guard v2WaitForBrowserConditionOffMain(
                            target.webView,
                            frameSelector: target.frameSelector,
                            conditionScript: selectorCondition,
                            timeoutMs: waitTimeoutMs
                        ) else {
                            return v2BrowserElementNotFoundResult(
                                actionName: actionName,
                                selector: selector,
                                attempts: attempt,
                                target: target
                            )
                        }
                        continue
                    }
                    if errorText == "not_found" {
                        return v2BrowserElementNotFoundResult(
                            actionName: actionName,
                            selector: selector,
                            attempts: retryAttempts,
                            target: target
                        )
                    }

                    return .err(code: "js_error", message: "Browser action failed", data: ["action": actionName, "selector": selector])
                }
            }

            return v2BrowserElementNotFoundResult(
                actionName: actionName,
                selector: selector,
                attempts: retryAttempts,
                target: target
            )
        }
    }

    nonisolated func v2BrowserEval(params: [String: Any]) -> V2CallResult {
        guard let script = v2String(params, "script") else {
            return .err(code: "invalid_params", message: "Missing script", data: nil)
        }

        switch v2ResolveBrowserOffMainTarget(params: params, requireDocument: true, activates: true) {
        case .result(let result):
            return result
        case .ready(let target):
            switch v2RunBrowserJavaScriptOffMain(
                target.webView,
                frameSelector: target.frameSelector,
                script: script,
                timeout: 10.0
            ) {
            case .failure(let message):
                return .err(code: "js_error", message: message, data: nil)
            case .success(let value):
                var response = target.responseEnvelope
                response["value"] = v2NormalizeJSValue(value)
                return .ok(response)
            }
        }
    }

    nonisolated func v2BrowserSnapshot(params: [String: Any]) -> V2CallResult {
        let interactiveOnly = v2Bool(params, "interactive") ?? false
        let includeCursor = v2Bool(params, "cursor") ?? false
        let compact = v2Bool(params, "compact") ?? false
        let maxDepth = max(0, v2Int(params, "max_depth") ?? v2Int(params, "maxDepth") ?? 12)
        let scopeSelector = v2String(params, "selector")

        return v2BrowserWithWorkerPanel(params: params, requireDocument: true) { target in
            let surfaceId = target.surfaceId
            let interactiveLiteral = interactiveOnly ? "true" : "false"
            let cursorLiteral = includeCursor ? "true" : "false"
            let compactLiteral = compact ? "true" : "false"
            let scopeLiteral = scopeSelector.map(v2JSONLiteral) ?? "null"

            let script = """
            (() => {
              const __interactiveOnly = \(interactiveLiteral);
              const __includeCursor = \(cursorLiteral);
              const __compact = \(compactLiteral);
              const __maxDepth = \(maxDepth);
              const __scopeSelector = \(scopeLiteral);

              const __normalize = (s) => String(s || '').replace(/\\s+/g, ' ').trim();
              const __interactiveRoles = new Set(['button','link','textbox','checkbox','radio','combobox','listbox','menuitem','menuitemcheckbox','menuitemradio','option','searchbox','slider','spinbutton','switch','tab','treeitem']);
              const __contentRoles = new Set(['heading','cell','gridcell','columnheader','rowheader','listitem','article','region','main','navigation']);
              const __structuralRoles = new Set(['generic','group','list','table','row','rowgroup','grid','treegrid','menu','menubar','toolbar','tablist','tree','directory','document','application','presentation','none']);

              const __isVisible = (el) => {
                try {
                  if (!el) return false;
                  const style = getComputedStyle(el);
                  const rect = el.getBoundingClientRect();
                  if (!style || !rect) return false;
                  if (rect.width <= 0 || rect.height <= 0) return false;
                  if (style.display === 'none' || style.visibility === 'hidden') return false;
                  if (parseFloat(style.opacity || '1') <= 0.01) return false;
                  return true;
                } catch (_) {
                  return false;
                }
              };

              const __implicitRole = (el) => {
                const tag = String(el.tagName || '').toLowerCase();
                if (tag === 'button') return 'button';
                if (tag === 'a' && el.hasAttribute('href')) return 'link';
                if (tag === 'input') {
                  const type = String(el.getAttribute('type') || 'text').toLowerCase();
                  if (type === 'checkbox') return 'checkbox';
                  if (type === 'radio') return 'radio';
                  if (type === 'submit' || type === 'button' || type === 'reset') return 'button';
                  return 'textbox';
                }
                if (tag === 'textarea') return 'textbox';
                if (tag === 'select') return 'combobox';
                if (tag === 'summary') return 'button';
                if (tag === 'h1' || tag === 'h2' || tag === 'h3' || tag === 'h4' || tag === 'h5' || tag === 'h6') return 'heading';
                if (tag === 'li') return 'listitem';
                return null;
              };

              const __nameFor = (el) => {
                const aria = __normalize(el.getAttribute('aria-label') || '');
                if (aria) return aria;
                const labelledBy = __normalize(el.getAttribute('aria-labelledby') || '');
                if (labelledBy) {
                  const text = labelledBy.split(/\\s+/).map((id) => document.getElementById(id)).filter(Boolean).map((n) => __normalize(n.textContent || '')).join(' ').trim();
                  if (text) return text;
                }
                if (el.tagName && String(el.tagName).toLowerCase() === 'input') {
                  const placeholder = __normalize(el.getAttribute('placeholder') || '');
                  if (placeholder) return placeholder;
                  const value = __normalize(el.value || '');
                  if (value) return value;
                }
                const title = __normalize(el.getAttribute('title') || '');
                if (title) return title;
                const text = __normalize(el.innerText || el.textContent || '');
                if (text) return text.slice(0, 120);
                return '';
              };

              const __cssPath = (el) => {
                if (!el || el.nodeType !== 1) return null;
                if (el.id) return '#' + CSS.escape(el.id);
                const parts = [];
                let cur = el;
                while (cur && cur.nodeType === 1) {
                  let part = String(cur.tagName || '').toLowerCase();
                  if (!part) break;
                  if (cur.id) {
                    part += '#' + CSS.escape(cur.id);
                    parts.unshift(part);
                    break;
                  }
                  const tag = part;
                  const parent = cur.parentElement;
                  if (parent) {
                    const siblings = Array.from(parent.children).filter((n) => String(n.tagName || '').toLowerCase() === tag);
                    if (siblings.length > 1) {
                      const index = siblings.indexOf(cur) + 1;
                      part += `:nth-of-type(${index})`;
                    }
                  }
                  parts.unshift(part);
                  cur = cur.parentElement;
                  if (parts.length >= 6) break;
                }
                return parts.join(' > ');
              };

              const __root = (() => {
                if (__scopeSelector) {
                  return document.querySelector(__scopeSelector) || document.body || document.documentElement;
                }
                return document.body || document.documentElement;
              })();

              const __entries = [];
              const __seen = new Set();
              const __appendEntry = (el, depth, forcedRole) => {
                if (!__isVisible(el)) return;
                const explicitRole = __normalize(el.getAttribute('role') || '').toLowerCase();
                const role = forcedRole || explicitRole || __implicitRole(el) || '';
                if (!role) return;

                if (__interactiveOnly && !__interactiveRoles.has(role)) return;
                if (!__interactiveOnly) {
                  const includeRole = __interactiveRoles.has(role) || __contentRoles.has(role);
                  if (!includeRole) return;
                  if (__compact && __structuralRoles.has(role)) {
                    const name = __nameFor(el);
                    if (!name) return;
                  }
                }

                const selector = __cssPath(el);
                if (!selector || __seen.has(selector)) return;
                __seen.add(selector);
                __entries.push({
                  selector,
                  role,
                  name: __nameFor(el),
                  depth
                });
              };

              const __walk = (node, depth) => {
                if (!node || depth > __maxDepth || node.nodeType !== 1) return;
                const el = node;
                __appendEntry(el, depth, null);
                for (const child of Array.from(el.children || [])) {
                  __walk(child, depth + 1);
                }
              };

              if (__root) {
                __walk(__root, 0);
              }

              if (__includeCursor && __root) {
                const all = Array.from(__root.querySelectorAll('*'));
                for (const el of all) {
                  if (!__isVisible(el)) continue;
                  const style = getComputedStyle(el);
                  const hasOnClick = typeof el.onclick === 'function' || el.hasAttribute('onclick');
                  const hasCursorPointer = style.cursor === 'pointer';
                  const tabIndex = el.getAttribute('tabindex');
                  const hasTabIndex = tabIndex != null && String(tabIndex) !== '-1';
                  if (!hasOnClick && !hasCursorPointer && !hasTabIndex) continue;
                  __appendEntry(el, 0, 'generic');
                  if (__entries.length >= 256) break;
                }
              }

              const body = document.body;
              const root = document.documentElement;
              return {
                title: __normalize(document.title || ''),
                url: String(location.href || ''),
                ready_state: String(document.readyState || ''),
                text: body ? String(body.innerText || '') : '',
                html: root ? String(root.outerHTML || '') : '',
                entries: __entries
              };
            })()
            """

            switch v2RunBrowserJavaScriptOffMain(target.webView, frameSelector: target.frameSelector, script: script, timeout: 10.0, useEval: false) {
            case .failure(let message):
                return .err(code: "js_error", message: message, data: nil)
            case .success(let value):
                guard let dict = value as? [String: Any] else {
                    return .err(code: "js_error", message: "Invalid snapshot payload", data: nil)
                }

                let title = (dict["title"] as? String) ?? ""
                let url = (dict["url"] as? String) ?? ""
                let readyState = (dict["ready_state"] as? String) ?? ""
                let text = (dict["text"] as? String) ?? ""
                let html = (dict["html"] as? String) ?? ""
                let entries = (dict["entries"] as? [[String: Any]]) ?? []

                var refs: [String: [String: Any]] = [:]
                var treeLines: [String] = []
                var seenSelectors: Set<String> = []

                for entry in entries {
                    guard let selector = entry["selector"] as? String,
                          !selector.isEmpty,
                          !seenSelectors.contains(selector) else {
                        continue
                    }
                    seenSelectors.insert(selector)

                    let roleRaw = (entry["role"] as? String) ?? "generic"
                    let role = roleRaw.isEmpty ? "generic" : roleRaw
                    let name = ((entry["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let depth = max(0, (entry["depth"] as? Int) ?? ((entry["depth"] as? NSNumber)?.intValue ?? 0))

                    guard let refToken = v2BrowserMainHop({ self.v2BrowserAllocateElementRef(surfaceId: surfaceId, selector: selector) }) else {

                        return v2BrowserMainHopTimeoutResult()

                    }
                    let shortRef = refToken.hasPrefix("@") ? String(refToken.dropFirst()) : refToken

                    var refInfo: [String: Any] = ["role": role]
                    if !name.isEmpty {
                        refInfo["name"] = name
                    }
                    refs[shortRef] = refInfo

                    let indent = String(repeating: "  ", count: depth)
                    var line = "\(indent)- \(role)"
                    if !name.isEmpty {
                        let cleanName = name.replacingOccurrences(of: "\"", with: "'")
                        line += " \"\(cleanName)\""
                    }
                    line += " [ref=\(shortRef)]"
                    treeLines.append(line)
                }

                let titleForTree = title.isEmpty ? "page" : title.replacingOccurrences(of: "\"", with: "'")
                var snapshotLines = ["- document \"\(titleForTree)\""]
                if !treeLines.isEmpty {
                    snapshotLines.append(contentsOf: treeLines)
                } else {
                    let excerpt = text
                        .replacingOccurrences(of: "\n", with: " ")
                        .replacingOccurrences(of: "\t", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !excerpt.isEmpty {
                        let clipped = String(excerpt.prefix(240)).replacingOccurrences(of: "\"", with: "'")
                        snapshotLines.append("- text \"\(clipped)\"")
                    } else {
                        snapshotLines.append("- (empty)")
                    }
                }
                let snapshotText = snapshotLines.joined(separator: "\n")

                var payload: [String: Any] = [
                    "workspace_id": target.workspaceId.uuidString,
                    "workspace_ref": target.responseEnvelope["workspace_ref"] ?? NSNull(),
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": target.responseEnvelope["surface_ref"] ?? NSNull(),
                    "snapshot": snapshotText,
                    "title": title,
                    "url": url,
                    "ready_state": readyState,
                    "page": [
                        "title": title,
                        "url": url,
                        "ready_state": readyState,
                        "text": text,
                        "html": html
                    ]
                ]
                if !refs.isEmpty {
                    payload["refs"] = refs
                }
                return .ok(payload)
            }
        }
    }

    nonisolated func v2BrowserWait(params: [String: Any]) -> V2CallResult {
        // C11-209: clamp, don't just lower-bound. The worker owns the wait now,
        // but this remains the caller-visible timeout and resource bound.
        let requestedTimeoutMs = v2Int(params, "timeout_ms") ?? Self.v2BrowserDefaultWaitTimeoutMs
        let timeoutMs = Self.v2ClampBrowserTimeoutMs(requestedTimeoutMs)
        let selectorRaw = v2BrowserSelector(params)

        let conditionScriptBase: String = {
            if let urlContains = v2String(params, "url_contains") {
                let literal = v2JSONLiteral(urlContains)
                return "String(location.href || '').includes(\(literal))"
            }
            if let textContains = v2String(params, "text_contains") {
                let literal = v2JSONLiteral(textContains)
                return "(document.body && String(document.body.innerText || '').includes(\(literal)))"
            }
            if let loadState = v2String(params, "load_state") {
                let normalizedLoadState = loadState.lowercased()
                if normalizedLoadState == "interactive" {
                    return """
                    (() => {
                      const __state = String(document.readyState || '').toLowerCase();
                      return __state === 'interactive' || __state === 'complete';
                    })()
                    """
                }
                let literal = v2JSONLiteral(normalizedLoadState)
                return "String(document.readyState || '').toLowerCase() === \(literal)"
            }
            if let fn = v2String(params, "function") {
                return "(() => { return !!(\(fn)); })()"
            }
            return "document.readyState === 'complete'"
        }()

        let conditionScript: String
        switch v2ResolveBrowserOffMainTarget(
            params: params,
            requireDocument: true,
            selectorRaw: selectorRaw
        ) {
        case .result(let result):
            return result
        case .ready(let target):
            if let selector = target.resolvedSelector {
                let literal = v2JSONLiteral(selector)
                conditionScript = "document.querySelector(\(literal)) !== null"
            } else {
                conditionScript = conditionScriptBase
            }

            if v2WaitForBrowserConditionOffMain(
                target.webView,
                frameSelector: target.frameSelector,
                conditionScript: conditionScript,
                timeoutMs: timeoutMs
            ) {
                var response = target.responseEnvelope
                response["waited"] = true
                return .ok(response)
            }
        }

        var timeoutData: [String: Any] = ["timeout_ms": timeoutMs]
        if timeoutMs != requestedTimeoutMs {
            timeoutData["requested_timeout_ms"] = requestedTimeoutMs
        }
        return .err(code: "timeout", message: "Condition not met before timeout", data: timeoutData)
    }

    nonisolated func v2BrowserClick(params: [String: Any]) -> V2CallResult {
        v2BrowserSelectorAction(params: params, actionName: "click", activates: true) { selectorLiteral in
            """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              el.scrollIntoView({ block: 'nearest', inline: 'nearest' });
              if (typeof el.click === 'function') {
                el.click();
              } else {
                el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window, detail: 1 }));
              }
              return { ok: true };
            })()
            """
        }
    }

    nonisolated func v2BrowserDblClick(params: [String: Any]) -> V2CallResult {
        v2BrowserSelectorAction(params: params, actionName: "dblclick", activates: true) { selectorLiteral in
            """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              el.scrollIntoView({ block: 'nearest', inline: 'nearest' });
              el.dispatchEvent(new MouseEvent('dblclick', { bubbles: true, cancelable: true, view: window, detail: 2 }));
              return { ok: true };
            })()
            """
        }
    }

    nonisolated func v2BrowserHover(params: [String: Any]) -> V2CallResult {
        v2BrowserSelectorAction(params: params, actionName: "hover") { selectorLiteral in
            """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              el.scrollIntoView({ block: 'nearest', inline: 'nearest' });
              el.dispatchEvent(new MouseEvent('mouseover', { bubbles: true, cancelable: true, view: window }));
              el.dispatchEvent(new MouseEvent('mouseenter', { bubbles: true, cancelable: true, view: window }));
              return { ok: true };
            })()
            """
        }
    }

    nonisolated func v2BrowserFocusElement(params: [String: Any]) -> V2CallResult {
        v2BrowserSelectorAction(params: params, actionName: "focus") { selectorLiteral in
            """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              if (typeof el.focus === 'function') el.focus();
              return { ok: true };
            })()
            """
        }
    }

    nonisolated func v2BrowserType(params: [String: Any]) -> V2CallResult {
        guard let text = v2String(params, "text") else {
            return .err(code: "invalid_params", message: "Missing text", data: nil)
        }
        return v2BrowserSelectorAction(params: params, actionName: "type", activates: true) { selectorLiteral in
            let textLiteral = v2JSONLiteral(text)
            return """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              if (typeof el.focus === 'function') el.focus();
              const chunk = String(\(textLiteral));
              if ('value' in el) {
                el.value = (el.value || '') + chunk;
                el.dispatchEvent(new Event('input', { bubbles: true }));
                el.dispatchEvent(new Event('change', { bubbles: true }));
              } else {
                el.textContent = (el.textContent || '') + chunk;
              }
              return { ok: true };
            })()
            """
        }
    }

    nonisolated func v2BrowserFill(params: [String: Any]) -> V2CallResult {
        // `fill` must allow empty strings so callers can clear existing input values.
        guard let text = v2RawString(params, "text") ?? v2RawString(params, "value") else {
            return .err(code: "invalid_params", message: "Missing text/value", data: nil)
        }
        return v2BrowserSelectorAction(params: params, actionName: "fill", activates: true) { selectorLiteral in
            let textLiteral = v2JSONLiteral(text)
            return """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              if (typeof el.focus === 'function') el.focus();
              const value = String(\(textLiteral));
              if ('value' in el) {
                el.value = value;
                el.dispatchEvent(new Event('input', { bubbles: true }));
                el.dispatchEvent(new Event('change', { bubbles: true }));
              } else {
                el.textContent = value;
              }
              return { ok: true };
            })()
            """
        }
    }

    nonisolated func v2BrowserPress(params: [String: Any]) -> V2CallResult {
        guard let key = v2String(params, "key") else {
            return .err(code: "invalid_params", message: "Missing key", data: nil)
        }

        return v2BrowserWithWorkerPanel(params: params, requireDocument: true, activates: true) { target in
            let surfaceId = target.surfaceId
            let keyLiteral = v2JSONLiteral(key)
            let script = """
            (() => {
              const target = document.activeElement || document.body || document.documentElement;
              if (!target) return { ok: false, error: 'not_found' };
              const k = String(\(keyLiteral));
              target.dispatchEvent(new KeyboardEvent('keydown', { key: k, bubbles: true, cancelable: true }));
              target.dispatchEvent(new KeyboardEvent('keypress', { key: k, bubbles: true, cancelable: true }));
              target.dispatchEvent(new KeyboardEvent('keyup', { key: k, bubbles: true, cancelable: true }));
              return { ok: true };
            })()
            """
            switch v2RunBrowserJavaScriptOffMain(target.webView, frameSelector: target.frameSelector, script: script) {
            case .failure(let message):
                return .err(code: "js_error", message: message, data: nil)
            case .success:
                var payload: [String: Any] = [
                    "workspace_id": target.workspaceId.uuidString,
                    "workspace_ref": target.responseEnvelope["workspace_ref"] ?? NSNull(),
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": target.responseEnvelope["surface_ref"] ?? NSNull()
                ]
                v2BrowserAppendPostSnapshot(params: params, surfaceId: surfaceId, payload: &payload)
                return .ok(payload)
            }
        }
    }

    nonisolated func v2BrowserKeyDown(params: [String: Any]) -> V2CallResult {
        guard let key = v2String(params, "key") else {
            return .err(code: "invalid_params", message: "Missing key", data: nil)
        }
        return v2BrowserWithWorkerPanel(params: params, requireDocument: true, activates: true) { target in
            let surfaceId = target.surfaceId
            let keyLiteral = v2JSONLiteral(key)
            let script = """
            (() => {
              const target = document.activeElement || document.body || document.documentElement;
              if (!target) return { ok: false, error: 'not_found' };
              const k = String(\(keyLiteral));
              target.dispatchEvent(new KeyboardEvent('keydown', { key: k, bubbles: true, cancelable: true }));
              return { ok: true };
            })()
            """
            switch v2RunBrowserJavaScriptOffMain(target.webView, frameSelector: target.frameSelector, script: script) {
            case .failure(let message):
                return .err(code: "js_error", message: message, data: nil)
            case .success:
                var payload: [String: Any] = [
                    "workspace_id": target.workspaceId.uuidString,
                    "workspace_ref": target.responseEnvelope["workspace_ref"] ?? NSNull(),
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": target.responseEnvelope["surface_ref"] ?? NSNull()
                ]
                v2BrowserAppendPostSnapshot(params: params, surfaceId: surfaceId, payload: &payload)
                return .ok(payload)
            }
        }
    }

    nonisolated func v2BrowserKeyUp(params: [String: Any]) -> V2CallResult {
        guard let key = v2String(params, "key") else {
            return .err(code: "invalid_params", message: "Missing key", data: nil)
        }
        return v2BrowserWithWorkerPanel(params: params, requireDocument: true, activates: true) { target in
            let surfaceId = target.surfaceId
            let keyLiteral = v2JSONLiteral(key)
            let script = """
            (() => {
              const target = document.activeElement || document.body || document.documentElement;
              if (!target) return { ok: false, error: 'not_found' };
              const k = String(\(keyLiteral));
              target.dispatchEvent(new KeyboardEvent('keyup', { key: k, bubbles: true, cancelable: true }));
              return { ok: true };
            })()
            """
            switch v2RunBrowserJavaScriptOffMain(target.webView, frameSelector: target.frameSelector, script: script) {
            case .failure(let message):
                return .err(code: "js_error", message: message, data: nil)
            case .success:
                var payload: [String: Any] = [
                    "workspace_id": target.workspaceId.uuidString,
                    "workspace_ref": target.responseEnvelope["workspace_ref"] ?? NSNull(),
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": target.responseEnvelope["surface_ref"] ?? NSNull()
                ]
                v2BrowserAppendPostSnapshot(params: params, surfaceId: surfaceId, payload: &payload)
                return .ok(payload)
            }
        }
    }

    nonisolated func v2BrowserCheck(params: [String: Any], checked: Bool) -> V2CallResult {
        v2BrowserSelectorAction(params: params, actionName: checked ? "check" : "uncheck", activates: true) { selectorLiteral in
            """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              if (!('checked' in el)) return { ok: false, error: 'not_checkable' };
              el.checked = \(checked ? "true" : "false");
              el.dispatchEvent(new Event('input', { bubbles: true }));
              el.dispatchEvent(new Event('change', { bubbles: true }));
              return { ok: true };
            })()
            """
        }
    }

    nonisolated func v2BrowserSelect(params: [String: Any]) -> V2CallResult {
        let selectedValue = v2String(params, "value") ?? v2String(params, "text")
        guard let selectedValue else {
            return .err(code: "invalid_params", message: "Missing value", data: nil)
        }
        return v2BrowserSelectorAction(params: params, actionName: "select", activates: true) { selectorLiteral in
            let valueLiteral = v2JSONLiteral(selectedValue)
            return """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              if (!('value' in el)) return { ok: false, error: 'not_select' };
              el.value = String(\(valueLiteral));
              el.dispatchEvent(new Event('input', { bubbles: true }));
              el.dispatchEvent(new Event('change', { bubbles: true }));
              return { ok: true };
            })()
            """
        }
    }

    nonisolated func v2BrowserScroll(params: [String: Any]) -> V2CallResult {
        let dx = v2Int(params, "dx") ?? 0
        let dy = v2Int(params, "dy") ?? 0
        let selectorRaw = v2BrowserSelector(params)

        return v2BrowserWithWorkerPanel(params: params, requireDocument: true, selectorRaw: selectorRaw) { target in
            let surfaceId = target.surfaceId
            let selector = target.resolvedSelector
            if selectorRaw != nil && selector == nil {
                return .err(code: "not_found", message: "Element reference not found", data: ["selector": selectorRaw ?? ""])
            }

            let script: String
            if let selector {
                let selectorLiteral = v2JSONLiteral(selector)
                script = """
                (() => {
                  const el = document.querySelector(\(selectorLiteral));
                  if (!el) return { ok: false, error: 'not_found' };
                  if (typeof el.scrollBy === 'function') {
                    el.scrollBy({ left: \(dx), top: \(dy), behavior: 'instant' });
                  } else {
                    el.scrollLeft += \(dx);
                    el.scrollTop += \(dy);
                  }
                  return { ok: true };
                })()
                """
            } else {
                script = "window.scrollBy({ left: \(dx), top: \(dy), behavior: 'instant' }); ({ ok: true })"
            }

            switch v2RunBrowserJavaScriptOffMain(target.webView, frameSelector: target.frameSelector, script: script) {
            case .failure(let message):
                return .err(code: "js_error", message: message, data: nil)
            case .success(let value):
                if let dict = value as? [String: Any],
                   let ok = dict["ok"] as? Bool,
                   !ok,
                   let errorText = dict["error"] as? String,
                   errorText == "not_found" {
                    if let selector {
                        return v2BrowserElementNotFoundResult(
                            actionName: "scroll",
                            selector: selector,
                            attempts: 1,
                            target: target
                        )
                    }
                    return .err(code: "not_found", message: "Element not found", data: ["selector": selector ?? ""])
                }
                var payload: [String: Any] = [
                    "workspace_id": target.workspaceId.uuidString,
                    "workspace_ref": target.responseEnvelope["workspace_ref"] ?? NSNull(),
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": target.responseEnvelope["surface_ref"] ?? NSNull()
                ]
                v2BrowserAppendPostSnapshot(params: params, surfaceId: surfaceId, payload: &payload)
                return .ok(payload)
            }
        }
    }

    nonisolated func v2BrowserScrollIntoView(params: [String: Any]) -> V2CallResult {
        v2BrowserSelectorAction(params: params, actionName: "scroll_into_view") { selectorLiteral in
            """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
              return { ok: true };
            })()
            """
        }
    }

    nonisolated func v2BrowserScreenshot(params: [String: Any]) -> V2CallResult {
        return v2BrowserWithWorkerPanel(params: params, requireDocument: false) { target in
            let surfaceId = target.surfaceId
            let gate = V2BrowserAwaitGate()
            let snapshotResult: Data?? = v2AwaitCallback(timeout: 5.0) { finish in
                Task { @MainActor in
                    guard gate.begin() else { return }
                    target.browserPanel.takeSnapshot { image in
                        guard gate.complete() else { return }
                        finish(image.flatMap { self.v2PNGData(from: $0) })
                    }
                }
            }

            guard let snapshotResult else {
                gate.cancel()
                return .err(code: "timeout", message: "Timed out waiting for snapshot", data: nil)
            }
            guard let imageData = snapshotResult else {
                return .err(code: "internal_error", message: "Failed to capture snapshot", data: nil)
            }

            var result: [String: Any] = [
                "workspace_id": target.workspaceId.uuidString,
                "workspace_ref": target.responseEnvelope["workspace_ref"] ?? NSNull(),
                "surface_id": surfaceId.uuidString,
                "surface_ref": target.responseEnvelope["surface_ref"] ?? NSNull(),
                "png_base64": imageData.base64EncodedString()
            ]

            // Best effort: keep screenshot data available even when temp-file writes fail.
            let screenshotsDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("c11-browser-screenshots", isDirectory: true)
            if (try? FileManager.default.createDirectory(at: screenshotsDirectory, withIntermediateDirectories: true)) != nil {
                bestEffortPruneTemporaryFiles(in: screenshotsDirectory)
                let timestampMs = Int(Date().timeIntervalSince1970 * 1000)
                let shortSurfaceId = String(surfaceId.uuidString.prefix(8))
                let shortRandomId = String(UUID().uuidString.prefix(8))
                let filename = "surface-\(shortSurfaceId)-\(timestampMs)-\(shortRandomId).png"
                let imageURL = screenshotsDirectory.appendingPathComponent(filename, isDirectory: false)
                if (try? imageData.write(to: imageURL, options: .atomic)) != nil {
                    result["path"] = imageURL.path
                    result["url"] = imageURL.absoluteString
                }
            }

            return .ok(result)
        }
    }

    nonisolated func v2BrowserGetText(params: [String: Any]) -> V2CallResult {
        v2BrowserSelectorAction(params: params, actionName: "get.text") { selectorLiteral in
            """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              return { ok: true, value: String(el.innerText || el.textContent || '') };
            })()
            """
        }
    }

    nonisolated func v2BrowserGetHTML(params: [String: Any]) -> V2CallResult {
        v2BrowserSelectorAction(params: params, actionName: "get.html") { selectorLiteral in
            """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              return { ok: true, value: String(el.outerHTML || '') };
            })()
            """
        }
    }

    nonisolated func v2BrowserGetValue(params: [String: Any]) -> V2CallResult {
        v2BrowserSelectorAction(params: params, actionName: "get.value") { selectorLiteral in
            """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              const value = ('value' in el) ? el.value : (el.textContent || '');
              return { ok: true, value: String(value || '') };
            })()
            """
        }
    }

    nonisolated func v2BrowserGetAttr(params: [String: Any]) -> V2CallResult {
        guard let attr = v2String(params, "attr") ?? v2String(params, "name") else {
            return .err(code: "invalid_params", message: "Missing attr/name", data: nil)
        }
        return v2BrowserSelectorAction(params: params, actionName: "get.attr") { selectorLiteral in
            let attrLiteral = v2JSONLiteral(attr)
            return """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              return { ok: true, value: el.getAttribute(String(\(attrLiteral))) };
            })()
            """
        }
    }

    func v2BrowserGetTitle(params: [String: Any]) -> V2CallResult {
        v2BrowserWithPanel(params: params) { _, ws, surfaceId, browserPanel in
            .ok([
                "workspace_id": ws.id.uuidString,
                "workspace_ref": v2Ref(kind: .workspace, uuid: ws.id),
                "surface_id": surfaceId.uuidString,
                "surface_ref": v2Ref(kind: .surface, uuid: surfaceId),
                "title": browserPanel.pageTitle
            ])
        }
    }

    nonisolated func v2BrowserGetCount(params: [String: Any]) -> V2CallResult {
        guard let selectorRaw = v2BrowserSelector(params) else {
            return .err(code: "invalid_params", message: "Missing selector", data: nil)
        }
        return v2BrowserWithWorkerPanel(params: params, requireDocument: true, selectorRaw: selectorRaw) { target in
            let surfaceId = target.surfaceId
            guard let selector = target.resolvedSelector else {
                return .err(code: "not_found", message: "Element reference not found", data: ["selector": selectorRaw])
            }
            let selectorLiteral = v2JSONLiteral(selector)
            let script = "document.querySelectorAll(\(selectorLiteral)).length"
            switch v2RunBrowserJavaScriptOffMain(target.webView, frameSelector: target.frameSelector, script: script) {
            case .failure(let message):
                return .err(code: "js_error", message: message, data: nil)
            case .success(let value):
                let count = (value as? NSNumber)?.intValue ?? 0
                return .ok([
                    "workspace_id": target.workspaceId.uuidString,
                    "workspace_ref": target.responseEnvelope["workspace_ref"] ?? NSNull(),
                    "surface_id": surfaceId.uuidString,
                    "surface_ref": target.responseEnvelope["surface_ref"] ?? NSNull(),
                    "count": count
                ])
            }
        }
    }

    nonisolated func v2BrowserGetBox(params: [String: Any]) -> V2CallResult {
        v2BrowserSelectorAction(params: params, actionName: "get.box") { selectorLiteral in
            """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              const r = el.getBoundingClientRect();
              return { ok: true, value: { x: r.x, y: r.y, width: r.width, height: r.height, top: r.top, left: r.left, right: r.right, bottom: r.bottom } };
            })()
            """
        }
    }

    nonisolated func v2BrowserGetStyles(params: [String: Any]) -> V2CallResult {
        let property = v2String(params, "property")
        return v2BrowserSelectorAction(params: params, actionName: "get.styles") { selectorLiteral in
            if let property {
                let propLiteral = v2JSONLiteral(property)
                return """
                (() => {
                  const el = document.querySelector(\(selectorLiteral));
                  if (!el) return { ok: false, error: 'not_found' };
                  const style = getComputedStyle(el);
                  return { ok: true, value: style.getPropertyValue(String(\(propLiteral))) };
                })()
                """
            }
            return """
            (() => {
              const el = document.querySelector(\(selectorLiteral));
              if (!el) return { ok: false, error: 'not_found' };
              const style = getComputedStyle(el);
              return { ok: true, value: {
                display: style.display,
                visibility: style.visibility,
                opacity: style.opacity,
                color: style.color,
                background: style.background,
                width: style.width,
                height: style.height
              } };
            })()
            """
        }
    }

}
