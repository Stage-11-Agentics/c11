import Foundation

/// `show.open` and `show.close` (C11H-228). Worker methods: the file check
/// and the load wait run on this connection's worker thread; the panel work
/// is one short main hop. The caller is the request's verified caller panel;
/// the machine is c11's own unless the relay set the caller's verified
/// machine on the request context. Neither is ever read from params.
extension TerminalController {
    nonisolated static let showWorkerMethods: Set<String> = [ShowSpec.openMethod, ShowSpec.closeMethod]

    nonisolated func v2ShowCommand(_ method: String, params: [String: Any]) -> V2CallResult {
        guard let caller = SocketCommandContext.current?.callerPanelId else {
            return .err(code: ShowSpec.Code.noCaller,
                        message: String(localized: "show.error.noCaller", defaultValue: "run c11 show inside a c11 panel"),
                        data: nil)
        }
        let origin = Self.showOrigin(caller: caller, context: SocketCommandContext.current)
        switch method {
        case ShowSpec.closeMethod: return v2ShowClose(caller: caller, params: params)
        default: return v2ShowOpen(caller: caller, origin: origin, params: params)
        }
    }

    /// Where the caller's files live: its verified machine through the relay
    /// (and its Incus container, from hc's own foreground facts), else here.
    nonisolated static func showOrigin(caller: UUID, context: SocketCommandContext?) -> ShowOrigin {
        guard let machine = context?.relayMachine else { return .local }
        let wanted = caller.uuidString.lowercased()
        let record = context?.hcInventory?.records.values.first {
            $0.labels["c11.panel"]?.lowercased() == wanted && $0.machineName == machine
        }
        // C11H-359 (L3): through the link that verified the caller, never
        // another link to the same machine name.
        return .remote(machine: machine, container: ShowOrigin.container(foregroundName: record?.foreground?.name,
                                                                         argv: record?.foreground?.argv),
                       link: context?.relayLink)
    }

    nonisolated func v2ShowOpen(caller: UUID, origin: ShowOrigin, params: [String: Any]) -> V2CallResult {
        guard let source = ShowSourceSpec(params["source"]) else {
            return .err(code: ShowSpec.Code.badSource,
                        message: String(localized: "show.error.badSource", defaultValue: "show needs an absolute path or a URL"),
                        data: nil)
        }
        let waitSeconds = min(max((params["wait_seconds"] as? NSNumber)?.doubleValue ?? ShowSpec.defaultWaitSeconds,
                                  ShowSpec.waitSecondsRange.lowerBound), ShowSpec.waitSecondsRange.upperBound)
        if case .remote(_, _, let link) = origin, source.kind == .path, link.flatMap({ ShowHosts.shared.link(for: $0) }) == nil {
            return .err(code: ShowSpec.Code.unreachable,
                        message: String(localized: "show.error.noLink", defaultValue: "c11 has no link to that machine right now"),
                        data: nil)
        }
        let fetcher: (any ShowFetcher)? = source.kind == .path ? origin.fetcher() : nil
        let initialStat: ShowFileStat?
        do {
            switch try ShowBlocking.run(seconds: 12, { await ShowPreflight.check(source, origin: origin, fetcher: fetcher) }) {
            case .success(let stat): initialStat = stat
            case .failure(let refused): return .err(code: refused.code, message: refused.message, data: nil)
            }
        } catch {
            return .err(code: ShowSpec.Code.unreachable, message: ShowFetchError.unreachable("").message, data: nil)
        }
        let request = ShowOpenRequest(caller: caller, source: source, origin: origin, fetcher: fetcher, initialStat: initialStat)
        // The panel work runs under this request's own context and command
        // policy: no focus mutation, no workspace switch, agent attribution.
        guard let opened = ShowMainHop.run(seconds: 10, {
            self.withSocketCommandPolicy(commandKey: ShowSpec.openMethod, isV2: true) {
                MainActor.assumeIsolated { ShowViewerController.shared.open(request) }
            }
        }) else {
            return .err(code: "timeout", message: Self.showMainTimeoutMessage, data: nil)
        }
        switch opened {
        case .failure(.noCaller):
            return .err(code: ShowSpec.Code.noCaller,
                        message: String(localized: "show.error.callerGone", defaultValue: "the calling panel is not in this c11"),
                        data: nil)
        case .failure(.placement):
            return .err(code: "internal_error",
                        message: String(localized: "show.error.placement", defaultValue: "c11 could not place the viewer"), data: nil)
        case .failure(.refused(let reason)):
            return .err(code: ShowSpec.Code.refusedURL, message: reason, data: nil)
        case .success(let (outcome, check)):
            // A live show reached c11: its record entry is done, and a row
            // for the same source left from an earlier away show goes.
            if case .remote(let machine, _, let link) = origin {
                DispatchQueue.main.async { MainActor.assumeIsolated { ShowAwayShows.shared.drop(panel: caller, source: source) } }
                if let recordID = params["record_id"] as? String, UUID(uuidString: recordID) != nil,
                   let store = link.flatMap({ ShowHosts.shared.link(for: $0) })?.records {
                    Task.detached { await ShowRecordDrain.mark(store: store, machine: machine, panel: caller, id: recordID, state: .opened) }
                }
            }
            let load = Self.showLoadReply(origin: origin, source: source, check: check, waitSeconds: waitSeconds)
            var payload: [String: Any] = [
                "viewer_panel_id": outcome.panel.uuidString,
                "viewer_panel_ref": outcome.ref ?? NSNull(),
                "workspace_id": outcome.workspace.uuidString,
                "viewer_kind": outcome.kind,
                "action": outcome.action.rawValue,
                "address": outcome.address,
                "machine": origin.machineName,
                "load": load,
            ]
            if let replaced = outcome.replaced { payload["replaced_panel_id"] = replaced.uuidString }
            return .ok(payload)
        }
    }

    /// C11-726: what `show.open` says about the viewer's load. This Mac's own
    /// agents get the whole check. A linked machine gets a bare status:
    /// `opened` for a URL, with nothing about what its viewer loaded, and
    /// for a file the status its entry document earned (settled at commit, so
    /// nothing the page does moves it). No size, count, HTTP status or reason
    /// goes back.
    nonisolated static func showLoadReply(origin: ShowOrigin, source: ShowSourceSpec, check: ShowLoadCheck,
                                          waitSeconds: Double) -> [String: Any] {
        guard origin.isRemote else { return check.wait(seconds: waitSeconds).dictionary }
        guard source.kind == .path else {
            // Nobody waits on a URL's check, so it settles on its own.
            DispatchQueue.main.asyncAfter(deadline: .now() + ShowViewerController.backgroundLoadSeconds) { [weak check] in
                check?.finish(ShowLoadResult(status: .timeout))
            }
            return ["status": ShowSpec.openedStatus]
        }
        return ["status": check.wait(seconds: waitSeconds).status.rawValue]
    }

    nonisolated static var showMainTimeoutMessage: String {
        String(localized: "show.error.mainTimeout", defaultValue: "c11's main thread did not answer")
    }

    nonisolated func v2ShowClose(caller: UUID, params: [String: Any]) -> V2CallResult {
        let source: ShowSourceSpec?
        if params["source"] == nil || params["source"] is NSNull {
            source = nil
        } else if let parsed = ShowSourceSpec(params["source"]) {
            source = parsed
        } else {
            return .err(code: ShowSpec.Code.badSource,
                        message: String(localized: "show.error.closeSource", defaultValue: "show close takes the path or URL you showed"),
                        data: nil)
        }
        guard let closed = ShowMainHop.run(seconds: 10, { () -> [UUID] in
            self.withSocketCommandPolicy(commandKey: ShowSpec.closeMethod, isV2: true) {
                MainActor.assumeIsolated {
                    ShowAwayShows.shared.drop(panel: caller, source: source)
                    return ShowViewerController.shared.close(caller: caller, source: source)
                }
            }
        }) else {
            return .err(code: "timeout", message: Self.showMainTimeoutMessage, data: nil)
        }
        return .ok(["closed": closed.count, "closed_panel_ids": closed.map(\.uuidString)])
    }
}

extension TerminalController {
    /// Browser verbs that never touch a panel's page: listing, creating, profiles.
    nonisolated static let showViewerExemptBrowserMethods: Set<String> = [
        "browser.open_split", "browser.panel.list", "browser.panel.new", "browser.url.get",
        "browser.profiles.list", "browser.profiles.add", "browser.profiles.rename",
        "browser.profiles.clear", "browser.profiles.delete",
    ]

    /// A shown viewer is display only: no browser verb may drive it, from any
    /// caller (C11H-228). The same holds for an operator-only panel (C11-754).
    /// Checked on the explicit target before dispatch; the focused-panel
    /// fallbacks check the resolved panel themselves.
    nonisolated static func showViewerBrowserRefusal(method: String, params: [String: Any]) -> V2CallResult? {
        guard !showViewerExemptBrowserMethods.contains(method) else { return nil }
        for key in ["surface_id", "panel_id", "tab_id"] {
            guard let raw = params[key] as? String, let id = UUID(uuidString: raw) else { continue }
            if ShowViewerIndex.shared.contains(id) { return showViewerDisplayOnly(id) }
            if OperatorOnlyBrowsers.shared.contains(id) { return operatorOnlyRefusal(id) }
        }
        return nil
    }

    nonisolated static func operatorOnlyRefusal(_ panel: UUID) -> V2CallResult {
        .err(code: OperatorOnlyBrowser.errorCode, message: OperatorOnlyBrowser.refusalMessage,
             data: ["surface_id": panel.uuidString])
    }

    /// C11-761: the refusal of a socket close that would take a page from the
    /// program that holds it. The operator's own closes never come this way.
    nonisolated static func heldPageRefusal(closing panels: some Sequence<UUID>) -> V2CallResult? {
        OperatorOnlyBrowsers.shared.held(closing: Set(panels)).map {
            .err(code: OperatorOnlyHold.errorCode, message: OperatorOnlyHold.refusalMessage, data: ["surface_id": $0.uuidString])
        }
    }

    /// The same refusal for a panel a handler has resolved itself (a short
    /// ref, or the focused panel).
    static func automationRefusal(_ panel: BrowserPanel) -> V2CallResult? {
        if panel.operatorOnly != nil { return operatorOnlyRefusal(panel.id) }
        return panel.showViewer == nil ? nil : showViewerDisplayOnly(panel.id)
    }

    nonisolated static func showViewerDisplayOnly(_ panel: UUID) -> V2CallResult {
        .err(code: ShowSpec.Code.displayOnly,
             message: String(localized: "show.error.displayOnly",
                             defaultValue: "This panel shows content for the operator and is display only. Use c11 show to refresh it, or open your own browser panel to test."),
             data: ["surface_id": panel.uuidString])
    }
}

/// The viewer panel ids, readable from any thread, with how a relayed read
/// names each linked machine's page viewer.
final class ShowViewerIndex: @unchecked Sendable {
    static let shared = ShowViewerIndex()
    private let lock = NSLock()
    private var ids: Set<UUID> = []
    private var faces: [UUID: ShowRelayFace] = [:]
    func insert(_ id: UUID, relayFace: ShowRelayFace? = nil) {
        lock.lock(); ids.insert(id); faces[id] = relayFace; lock.unlock()
    }
    func remove(_ id: UUID) { lock.lock(); ids.remove(id); faces[id] = nil; lock.unlock() }
    func contains(_ id: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return ids.contains(id) }
    var relayFaces: [UUID: ShowRelayFace] { lock.lock(); defer { lock.unlock() }; return faces }
}

/// C11-726: what a relayed read reports for a linked machine's page viewer.
struct ShowRelayFace: Equatable, Sendable {
    let title: String
    let url: String
}

/// C11-726: a linked machine's show stays blind on this Mac. Every relayed
/// reply passes here: wherever it describes one of that machine's page
/// viewers (by any id key), the title and URL become what was shown, never
/// what the page set or where it went since. A reply that names a viewer
/// but cannot be read as JSON is not sent.
enum ShowRelayRedaction {
    static let idKeys = ["id", "surface_id", "panel_id", "tab_id", "viewer_panel_id"]
    static let titleKeys = ["title", "surface_title", "actual_title"]

    static func apply(_ line: String, faces: [UUID: ShowRelayFace] = ShowViewerIndex.shared.relayFaces) -> String {
        guard !faces.isEmpty else { return line }
        let upper = line.uppercased()
        guard faces.keys.contains(where: { upper.contains($0.uuidString) }) else { return line }
        let byID = Dictionary(uniqueKeysWithValues: faces.map { ($0.key.uuidString, $0.value) })
        let body = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let trailing = String(line.reversed().prefix(while: \.isWhitespace).reversed())
        guard let object = try? JSONSerialization.jsonObject(with: Data(body.utf8), options: [.fragmentsAllowed]),
              let data = try? JSONSerialization.data(withJSONObject: redact(object, faces: byID), options: [.fragmentsAllowed])
        else {
            return C11RelayPolicy.v2Reply(id: nil, error: .init(code: "internal_error",
                message: String(localized: "show.relay.unreadable", defaultValue: "c11 could not answer this read")))
        }
        return String(decoding: data, as: UTF8.self) + trailing
    }

    static func redact(_ value: Any, faces: [String: ShowRelayFace]) -> Any {
        if let array = value as? [Any] { return array.map { redact($0, faces: faces) } }
        guard var object = value as? [String: Any] else { return value }
        for (key, child) in object { object[key] = redact(child, faces: faces) }
        if let face = idKeys.lazy.compactMap({ (object[$0] as? String).flatMap { faces[$0.uppercased()] } }).first {
            for key in titleKeys where object[key] != nil { object[key] = face.title }
            if object["url"] != nil { object["url"] = face.url }
        }
        if let parent = (object["parent_panel_id"] as? String).flatMap({ faces[$0.uppercased()] }),
           object["parent_panel_title"] != nil {
            object["parent_panel_title"] = parent.title
        }
        return object
    }
}

/// Runs async work from a socket worker thread and waits for it, bounded.
/// Never called on main.
enum ShowBlocking {
    struct Timeout: Error {}

    static func run<T: Sendable>(seconds: Double, _ body: @escaping @Sendable () async throws -> T) throws -> T {
        precondition(!Thread.isMainThread, "ShowBlocking.run must not block main")
        let semaphore = DispatchSemaphore(value: 0)
        let box = ShowResultBox<T>()
        Task.detached(priority: .userInitiated) {
            do { box.set(.success(try await body())) } catch { box.set(.failure(error)) }
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + seconds) == .success, let result = box.get() else { throw Timeout() }
        return try result.get()
    }
}

/// One asynchronous hop to main for the panel work, waited on from the worker
/// (never `DispatchQueue.main.sync`), bounded so a busy main cannot wedge the
/// connection.
enum ShowMainHop {
    static func run<T>(seconds: Double, _ body: @escaping @MainActor () -> T) -> T? {
        if Thread.isMainThread { return MainActor.assumeIsolated { body() } }
        let semaphore = DispatchSemaphore(value: 0)
        let box = ShowResultBox<T>()
        // The worker's request context (caller, method, focus policy) rides
        // along to main, as the socket's own main hops carry it.
        let context = SocketCommandContext.current
        DispatchQueue.main.async {
            box.set(.success(SocketCommandContext.withContext(context) { MainActor.assumeIsolated { body() } }))
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + seconds) == .success else { return nil }
        return try? box.get()?.get()
    }
}

final class ShowResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<T, Error>?
    func set(_ result: Result<T, Error>) { lock.lock(); value = result; lock.unlock() }
    func get() -> Result<T, Error>? { lock.lock(); defer { lock.unlock() }; return value }
}
