import AppKit
import SwiftUI
import Bonsplit
import CoreServices
import UserNotifications
import Sentry
import WebKit
import Combine
import ObjectiveC.runtime
import Darwin

/// Launch-only arbitration. This policy never signals another process; the
/// caller may yield only its own newcomer before initializing session state.
enum SingleInstancePolicy {
    struct ProcessDescriptor {
        let pid: pid_t
        let bundleIdentifier: String?
        let launchDate: Date?
        let isTerminated: Bool
        let isFinishedLaunching: Bool
        let executableURL: URL?
        let bundleExecutableURL: URL?
    }

    static func isRealMainApplication(
        _ process: ProcessDescriptor,
        matchingBundleIdentifier bundleIdentifier: String
    ) -> Bool {
        guard !bundleIdentifier.isEmpty,
              process.pid > 0,
              !process.isTerminated,
              process.bundleIdentifier == bundleIdentifier,
              let actual = process.executableURL, actual.isFileURL,
              let declared = process.bundleExecutableURL, declared.isFileURL else {
            return false
        }
        let canonicalActual = actual.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalDeclared = declared.standardizedFileURL.resolvingSymlinksInPath()
        // Launch Services can attribute an embedded CLI/helper to the app's
        // registration. Even incomplete or misleading bundle metadata must
        // not let the shipped CLI participate as a main application.
        let embeddedCLISuffixes = c11CLICommandNames.map { "/Contents/Resources/bin/" + $0 }
        guard !embeddedCLISuffixes.contains(where: { actual.path.hasSuffix($0) || canonicalActual.path.hasSuffix($0) }) else {
            return false
        }
        // Use THAT process's bundle executable, not Bundle.main: real copied
        // apps with the same identifier participate, and symlinks still match.
        return canonicalActual == canonicalDeclared
    }

    /// Returns the other process to activate when this newcomer loses, or nil
    /// when it may proceed. Finished apps take precedence over unfinished
    /// newcomers, even if their launch date is unavailable. Within either
    /// group, missing dates sort oldest conservatively; known dates sort by
    /// age, then PID breaks all ties. This is a total order independent of
    /// which contender calls it, avoiding mutual yield on simultaneous starts.
    static func incumbent(
        current: ProcessDescriptor,
        running: [ProcessDescriptor]
    ) -> ProcessDescriptor? {
        guard let bundleIdentifier = current.bundleIdentifier,
              isRealMainApplication(current, matchingBundleIdentifier: bundleIdentifier) else {
            return nil
        }
        let candidates = running.filter {
            $0.pid != current.pid && isRealMainApplication($0, matchingBundleIdentifier: bundleIdentifier)
        }
        let winner = (candidates + [current]).min(by: precedes)
        return winner?.pid == current.pid ? nil : winner
    }

    private static func precedes(_ lhs: ProcessDescriptor, _ rhs: ProcessDescriptor) -> Bool {
        if lhs.isFinishedLaunching != rhs.isFinishedLaunching {
            return lhs.isFinishedLaunching
        }
        switch (lhs.launchDate, rhs.launchDate) {
        case (nil, .some): return true
        case (.some, nil): return false
        case let (.some(left), .some(right)) where left != right: return left < right
        default: return lhs.pid < rhs.pid
        }
    }
}

/// Every name the bundled CLI answers to: `c11`, the `cmux` compat alias, and the
/// four 11mux names, which ship as symlinks to `c11` in `Contents/Resources/bin`.
let c11CLICommandNames = ["c11", "cmux", "11mux", "elevenmux", "mux11", "muxeleven"]

/// Input-only aliases for the `C11_*` environment namespace, from the 11mux
/// rename: the app exports `C11_*` and `CMUX_*` only, and reads `MUX11_*`,
/// `ELEVENMUX_*` and `MUXELEVEN_*` as fallbacks. `11MUX_*` cannot exist: a shell
/// variable name cannot start with a digit. Order is precedence when two
/// aliases disagree.
let c11EnvAliasPrefixes = ["MUX11_", "ELEVENMUX_", "MUXELEVEN_"]

/// The `C11_*` and `CMUX_*` values that alias-prefixed variables in `environment`
/// fill in, and one notice per name whose aliases disagree.
///
/// Fill-only, like `CMUX_*` is for `C11_*`: an alias never replaces a set
/// `C11_*` or `CMUX_*` value. Launchers and every panel set those explicitly,
/// so a stray exported alias must not redirect them (the C11-155 inheritance
/// hazard). Empty alias values are ignored. Pure; the caller applies the result.
func c11EnvAliasOverrides(in environment: [String: String]) -> (values: [String: String], conflicts: [String]) {
    func isSet(_ key: String) -> Bool {
        !(environment[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var chosen: [String: (key: String, value: String)] = [:]
    var conflicts: [String] = []
    for prefix in c11EnvAliasPrefixes {
        for key in environment.keys.sorted() where key.hasPrefix(prefix) && key.count > prefix.count && isSet(key) {
            let value = environment[key] ?? ""
            let suffix = String(key.dropFirst(prefix.count))
            if let earlier = chosen[suffix] {
                if earlier.value != value {
                    conflicts.append("\(earlier.key) and \(key) disagree; using \(earlier.key)")
                }
            } else {
                chosen[suffix] = (key, value)
            }
        }
    }
    var values: [String: String] = [:]
    for (suffix, pick) in chosen where !isSet("C11_" + suffix) && !isSet("CMUX_" + suffix) {
        values["C11_" + suffix] = pick.value
        values["CMUX_" + suffix] = pick.value
    }
    return (values, conflicts)
}

/// Applies `c11EnvAliasOverrides` to this process's environment, then unsets
/// the aliases so child processes inherit only the canonical names. Running it
/// again is a no-op.
func applyC11EnvAliasOverrides() {
    let environment = ProcessInfo.processInfo.environment
    let overrides = c11EnvAliasOverrides(in: environment)
    for (key, value) in overrides.values {
        setenv(key, value, 1)
    }
    for key in environment.keys where c11EnvAliasPrefixes.contains(where: { key.hasPrefix($0) }) {
        unsetenv(key)
    }
    for notice in overrides.conflicts {
        // fputs, not FileHandle: a closed stderr must not raise an ObjC exception.
        fputs("c11: \(notice)\n", stderr)
    }
}

// Mirrors CMUX_* ↔ C11_* env vars so callers can use either prefix, after
// applying any MUX11_* / ELEVENMUX_* / MUXELEVEN_* input aliases.
// Why: binary rename from `cmux` to `c11` keeps both namespaces live during transition.
func mirrorC11CmuxEnv() {
    applyC11EnvAliasOverrides()
    fillC11EnvFromLegacyNames()
    let env = ProcessInfo.processInfo.environment
    for (key, value) in env {
        if key.hasPrefix("CMUX_") {
            let mirror = "C11_" + String(key.dropFirst(5))
            if env[mirror] == nil { setenv(mirror, value, 1) }
        } else if key.hasPrefix("C11_") {
            let mirror = "CMUX_" + String(key.dropFirst(4))
            if env[mirror] == nil { setenv(mirror, value, 1) }
        }
    }
}

/// The canonical `C11_*` twin for a managed `CMUX_*` env key, or `nil` when
/// `key` isn't a `CMUX_`-prefixed name. Used when building a surface's
/// environment so every managed `CMUX_*` var is exported under its `C11_*`
/// name too — agents can then rely on the project-convention names
/// (`$C11_SURFACE_ID`, `$C11_TAB_ID`, `$C11_SHELL_INTEGRATION`, …) rather than
/// the legacy `$CMUX_*` aliases. Non-`CMUX_` keys (PATH, ZDOTDIR) return nil.
func c11TwinKey(forCmuxKey key: String) -> String? {
    guard key.hasPrefix("CMUX_") else { return nil }
    return "C11_" + key.dropFirst(5)
}

/// Reads a c11 environment value, preferring the canonical `C11_*` name and
/// falling back to the legacy `CMUX_*` twin. Pass the canonical `C11_*` key.
///
/// This is the read-side mirror of `c11TwinKey(forCmuxKey:)` (which dual-writes
/// a `C11_*` twin for every managed `CMUX_*` var exported to child surfaces).
/// Keeping the `CMUX_*` fallback preserves compatibility for any launch
/// environment — scripts, schemes, or external callers — still setting the
/// legacy name. Project convention is to author `C11_*` everywhere; the binary
/// keeps reading `CMUX_*` so nothing in flight breaks.
func c11Env(_ canonicalKey: String, in environment: [String: String]) -> String? {
    if let value = environment[canonicalKey] { return value }
    if canonicalKey.hasPrefix("C11_") {
        return environment["CMUX_" + canonicalKey.dropFirst(4)]
    }
    return nil
}

/// Small completion box for bounded detached lifecycle work. The semaphore
/// orders reads in current call sites; the lock also keeps late timeout-path
/// writes memory-safe after the caller has returned.
private final class LifecycleResultBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?

    func set(_ value: Value) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    func get() -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

final class MainWindowHostingView<Content: View>: NSHostingView<Content> {
    private let zeroSafeAreaLayoutGuide = NSLayoutGuide()

    override var safeAreaInsets: NSEdgeInsets { NSEdgeInsetsZero }
    override var safeAreaRect: NSRect { bounds }
    override var safeAreaLayoutGuide: NSLayoutGuide { zeroSafeAreaLayoutGuide }

    required init(rootView: Content) {
        super.init(rootView: rootView)
        addLayoutGuide(zeroSafeAreaLayoutGuide)
        NSLayoutConstraint.activate([
            zeroSafeAreaLayoutGuide.leadingAnchor.constraint(equalTo: leadingAnchor),
            zeroSafeAreaLayoutGuide.trailingAnchor.constraint(equalTo: trailingAnchor),
            zeroSafeAreaLayoutGuide.topAnchor.constraint(equalTo: topAnchor),
            zeroSafeAreaLayoutGuide.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        guard GraphChurnMeter.isEnabled else {
            super.layout()
            return
        }
        let started = ProcessInfo.processInfo.systemUptime
        super.layout()
        GraphChurnMeter.noteRootLayout(seconds: ProcessInfo.processInfo.systemUptime - started)
    }
}

/// C11H-238: view-only clocks stop while c11 is in the background.
/// (C11H-278: the coarse `SidebarDecayClock` stops while no window is visible.)
///
/// The activity-mark clock drives every animated mark at 5 Hz, and each tick is
/// a SwiftUI transaction that re-lays out the window. Covered, minimized or
/// hidden, a window shows nothing; with another app active, the marks hold
/// their state still, which is what their `scenePhase == .active` gate always
/// meant (macOS keeps an AppKit-hosted scene active). The clock pauses in
/// either case and resumes with one immediate publish when c11 is active with
/// a window visible. The model, the socket and notifications are untouched.
@MainActor
final class WindowVisibilityGate {
    static let shared = WindowVisibilityGate()

    private(set) var anyWindowVisible = true
    private var observers: [NSObjectProtocol] = []

    func install() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        for name in [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didBecomeKeyNotification,
            NSApplication.didHideNotification,
            NSApplication.didUnhideNotification,
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
        ] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            })
        }
        refresh()
    }

    private(set) var appActive = true

    func refresh() {
        apply(anyVisible: Self.anyVisible(NSApp.windows), appActive: NSApp.isActive)
    }

    /// The gate's decision, separate from AppKit so it can be driven in tests.
    /// C11H-278: the coarse decay clock (description ages, decay pills) stops
    /// only while no window is visible: a visible c11 behind another app is
    /// still read, so its ages keep moving.
    func apply(
        anyVisible: Bool,
        appActive: Bool = true,
        clock: BonsplitActivityAnimationClock = .shared,
        decayClock: SidebarDecayClock = .shared
    ) {
        anyWindowVisible = anyVisible
        self.appActive = appActive
        clock.isPaused = !(anyVisible && appActive)
        decayClock.isPaused = !anyVisible
        GraphChurnMeter.noteVisibility(active: appActive, visible: anyVisible)
    }

    static func anyVisible(_ windows: [NSWindow]) -> Bool {
        windows.contains { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) }
    }
}

private enum CmuxThemeNotifications {
    static let reloadConfig = Notification.Name(C11Identity.themesReloadNotificationName)
}

#if DEBUG
enum CmuxTypingTiming {
    static let isEnabled: Bool = {
        let environment = ProcessInfo.processInfo.environment
        if environment["CMUX_TYPING_TIMING_LOGS"] == "1" || environment["CMUX_KEY_LATENCY_PROBE"] == "1" {
            return true
        }
        let defaults = UserDefaults.standard
        return defaults.bool(forKey: "cmuxTypingTimingLogs") || defaults.bool(forKey: "cmuxKeyLatencyProbe")
    }()
    static let isVerboseProbeEnabled: Bool = {
        let environment = ProcessInfo.processInfo.environment
        if environment["CMUX_KEY_LATENCY_PROBE"] == "1" {
            return true
        }
        return UserDefaults.standard.bool(forKey: "cmuxKeyLatencyProbe")
    }()
    private static let delayLogThresholdMs: Double = 6.0
    private static let durationLogThresholdMs: Double = 1.0

    @inline(__always)
    static func start() -> TimeInterval? {
        guard isEnabled else { return nil }
        return ProcessInfo.processInfo.systemUptime
    }

    @inline(__always)
    static func logEventDelay(path: String, event: NSEvent) {
        guard isEnabled else { return }
        guard event.timestamp > 0 else { return }
        let delayMs = max(0, (ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000.0)
        guard shouldLog(delayMs: delayMs, elapsedMs: nil) else { return }
        dlog("typing.delay path=\(path) delayMs=\(format(delayMs)) \(eventFields(event))")
    }

    @inline(__always)
    static func logDuration(path: String, startedAt: TimeInterval?, event: NSEvent? = nil, extra: String? = nil) {
        CmuxMainThreadTurnProfiler.endMeasure(path, startedAt: startedAt)
        guard let startedAt else { return }
        let elapsedMs = max(0, (ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0)
        let delayMs: Double? = {
            guard let event, event.timestamp > 0 else { return nil }
            return max(0, (ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000.0)
        }()
        guard shouldLog(delayMs: delayMs, elapsedMs: elapsedMs) else { return }
        var line = "typing.timing path=\(path) elapsedMs=\(format(elapsedMs))"
        if let event {
            line += " \(eventFields(event))"
            if let delayMs {
                line += " delayMs=\(format(delayMs))"
            }
        }
        if let extra, !extra.isEmpty {
            line += " \(extra)"
        }
        dlog(line)
    }

    @inline(__always)
    static func logBreakdown(
        path: String,
        totalMs: Double,
        event: NSEvent? = nil,
        thresholdMs: Double = 2.0,
        parts: [(String, Double)],
        extra: String? = nil
    ) {
        guard isEnabled else { return }
        let delayMs: Double? = {
            guard let event, event.timestamp > 0 else { return nil }
            return max(0, (ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000.0)
        }()
        let hasSlowPart = parts.contains { $0.1 >= thresholdMs }
        guard isVerboseProbeEnabled || totalMs >= thresholdMs || hasSlowPart || (delayMs ?? 0) >= delayLogThresholdMs else {
            return
        }
        var line = "typing.phase path=\(path) totalMs=\(format(totalMs))"
        if let event {
            line += " \(eventFields(event))"
        }
        if let delayMs {
            line += " delayMs=\(format(delayMs))"
        }
        for (name, value) in parts where isVerboseProbeEnabled || value >= 0.05 {
            line += " \(name)=\(format(value))"
        }
        if let extra, !extra.isEmpty {
            line += " \(extra)"
        }
        dlog(line)
    }

    @inline(__always)
    private static func eventFields(_ event: NSEvent) -> String {
        "eventType=\(event.type.rawValue) keyCode=\(event.keyCode) mods=\(event.modifierFlags.rawValue) repeat=\(event.isARepeat ? 1 : 0)"
    }

    @inline(__always)
    private static func shouldLog(delayMs: Double?, elapsedMs: Double?) -> Bool {
        if isVerboseProbeEnabled {
            return true
        }
        if let delayMs, delayMs >= delayLogThresholdMs {
            return true
        }
        if let elapsedMs, elapsedMs >= durationLogThresholdMs {
            return true
        }
        return false
    }

    @inline(__always)
    private static func format(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}

final class CmuxMainRunLoopStallMonitor {
    static let shared = CmuxMainRunLoopStallMonitor()

    private let thresholdMs: Double = 8.0
    private var observer: CFRunLoopObserver?
    private var installed = false
    private var lastActivity: CFRunLoopActivity?
    private var lastTimestamp: TimeInterval?

    private init() {}

    func installIfNeeded() {
        guard CmuxTypingTiming.isEnabled else { return }
        guard !installed else { return }

        var context = CFRunLoopObserverContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        observer = CFRunLoopObserverCreate(
            kCFAllocatorDefault,
            CFRunLoopActivity.allActivities.rawValue,
            true,
            CFIndex.max,
            { _, activity, info in
                guard let info else { return }
                let monitor = Unmanaged<CmuxMainRunLoopStallMonitor>.fromOpaque(info).takeUnretainedValue()
                monitor.handle(activity: activity)
            },
            &context
        )

        guard let observer else { return }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        installed = true
    }

    private func handle(activity: CFRunLoopActivity) {
        let now = ProcessInfo.processInfo.systemUptime
        defer {
            lastActivity = activity
            lastTimestamp = now
        }

        guard let lastActivity, let lastTimestamp else { return }
        let elapsedMs = max(0, (now - lastTimestamp) * 1000.0)
        guard elapsedMs >= thresholdMs else { return }
        if lastActivity == .beforeWaiting && activity == .afterWaiting {
            return
        }

        let mode = CFRunLoopCopyCurrentMode(CFRunLoopGetMain()).map { String(describing: $0) } ?? "nil"
        let firstResponder = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let currentEvent = NSApp.currentEvent.map {
            "eventType=\($0.type.rawValue) keyCode=\($0.keyCode) mods=\($0.modifierFlags.rawValue)"
        } ?? "event=nil"
        dlog(
            "runloop.stall gapMs=\(String(format: "%.2f", elapsedMs)) prev=\(label(for: lastActivity)) " +
            "next=\(label(for: activity)) mode=\(mode) firstResponder=\(firstResponder) \(currentEvent)"
        )
    }

    private func label(for activity: CFRunLoopActivity) -> String {
        switch activity {
        case .entry:
            return "entry"
        case .beforeTimers:
            return "beforeTimers"
        case .beforeSources:
            return "beforeSources"
        case .beforeWaiting:
            return "beforeWaiting"
        case .afterWaiting:
            return "afterWaiting"
        case .exit:
            return "exit"
        default:
            return "unknown(\(activity.rawValue))"
        }
    }
}

final class CmuxMainThreadTurnProfiler {
    static let shared = CmuxMainThreadTurnProfiler()

    private struct BucketStats {
        var count: Int = 0
        var totalMs: Double = 0
        var maxMs: Double = 0
    }

    private let trackedThresholdMs: Double = 3.0
    private let countThreshold: Int = 16
    private var observer: CFRunLoopObserver?
    private var installed = false
    private var turnStart: TimeInterval?
    private var buckets: [String: BucketStats] = [:]

    private init() {}

    @inline(__always)
    static func endMeasure(_ bucket: String, startedAt: TimeInterval?) {
        guard let startedAt, CmuxTypingTiming.isEnabled, Thread.isMainThread else { return }
        let elapsedMs = max(0, (ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0)
        shared.record(bucket: bucket, elapsedMs: elapsedMs, count: 1)
    }

    func installIfNeeded() {
        guard CmuxTypingTiming.isEnabled else { return }
        guard !installed else { return }

        var context = CFRunLoopObserverContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        observer = CFRunLoopObserverCreate(
            kCFAllocatorDefault,
            CFRunLoopActivity.allActivities.rawValue,
            true,
            CFIndex.max,
            { _, activity, info in
                guard let info else { return }
                let profiler = Unmanaged<CmuxMainThreadTurnProfiler>.fromOpaque(info).takeUnretainedValue()
                profiler.handle(activity: activity)
            },
            &context
        )

        guard let observer else { return }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        installed = true
    }

    private func handle(activity: CFRunLoopActivity) {
        let now = ProcessInfo.processInfo.systemUptime
        switch activity {
        case .entry, .afterWaiting:
            turnStart = now
            buckets.removeAll(keepingCapacity: true)
        case .beforeWaiting, .exit:
            flushTurn(at: now, nextActivity: activity)
        default:
            break
        }
    }

    private func record(bucket: String, elapsedMs: Double, count: Int) {
        if turnStart == nil {
            turnStart = ProcessInfo.processInfo.systemUptime
        }
        var stats = buckets[bucket, default: BucketStats()]
        stats.count += count
        stats.totalMs += elapsedMs
        stats.maxMs = max(stats.maxMs, elapsedMs)
        buckets[bucket] = stats
    }

    private func flushTurn(at now: TimeInterval, nextActivity: CFRunLoopActivity) {
        defer {
            turnStart = nil
            buckets.removeAll(keepingCapacity: true)
        }

        guard let turnStart else { return }
        guard !buckets.isEmpty else { return }

        let turnMs = max(0, (now - turnStart) * 1000.0)
        let trackedMs = buckets.values.reduce(0) { $0 + $1.totalMs }
        let totalCount = buckets.values.reduce(0) { $0 + $1.count }
        guard trackedMs >= trackedThresholdMs || totalCount >= countThreshold else { return }

        let mode = CFRunLoopCopyCurrentMode(CFRunLoopGetMain()).map { String(describing: $0) } ?? "nil"
        let firstResponder = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let eventSummary = NSApp.currentEvent.map {
            "eventType=\($0.type.rawValue) keyCode=\($0.keyCode) mods=\($0.modifierFlags.rawValue)"
        } ?? "event=nil"
        let bucketSummary = buckets
            .sorted {
                if abs($0.value.totalMs - $1.value.totalMs) > 0.01 {
                    return $0.value.totalMs > $1.value.totalMs
                }
                return $0.value.count > $1.value.count
            }
            .prefix(8)
            .map { key, value in
                if value.totalMs > 0.05 || value.maxMs > 0.05 {
                    return "\(key)=\(value.count)/\(String(format: "%.2f", value.totalMs))/\(String(format: "%.2f", value.maxMs))"
                }
                return "\(key)=\(value.count)"
            }
            .joined(separator: " ")

        dlog(
            "main.turn.work turnMs=\(String(format: "%.2f", turnMs)) trackedMs=\(String(format: "%.2f", trackedMs)) totalCount=\(totalCount) " +
            "next=\(label(for: nextActivity)) mode=\(mode) firstResponder=\(firstResponder) \(eventSummary) " +
            "\(bucketSummary)"
        )
    }

    private func label(for activity: CFRunLoopActivity) -> String {
        switch activity {
        case .entry:
            return "entry"
        case .beforeTimers:
            return "beforeTimers"
        case .beforeSources:
            return "beforeSources"
        case .beforeWaiting:
            return "beforeWaiting"
        case .afterWaiting:
            return "afterWaiting"
        case .exit:
            return "exit"
        default:
            return "unknown(\(activity.rawValue))"
        }
    }
}
#endif

enum FinderServicePathResolver {
    private static func canonicalTargetComponents(_ url: URL) -> [String] {
        // Foundation may leave the entire path unresolved when its final
        // component is absent. Resolve the existing ancestor first so a
        // missing descendant reached through a bundle symlink is still self.
        var ancestor = url.standardizedFileURL
        var missingComponents: [String] = []
        while ancestor.path != "/", !FileManager.default.fileExists(atPath: ancestor.path) {
            missingComponents.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        return ancestor.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            + missingComponents.reversed()
    }

    static func servicePathURLs(from pasteboard: NSPasteboard) -> [URL] {
        if let pathURLs = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !pathURLs.isEmpty {
            return pathURLs
        }

        let filenamesType = NSPasteboard.PasteboardType(rawValue: "NSFilenamesPboardType")
        if let paths = pasteboard.propertyList(forType: filenamesType) as? [String] {
            let urls = paths.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map { URL(fileURLWithPath: $0) }
            if !urls.isEmpty {
                return urls
            }
        }

        if let raw = pasteboard.string(forType: .string), !raw.isEmpty {
            return raw
                .split(whereSeparator: \.isNewline)
                .compactMap { line -> URL? in
                    let text = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return nil }
                    if let url = URL(string: text), url.scheme != nil {
                        return url.isFileURL ? url : nil
                    }
                    return URL(fileURLWithPath: text)
                }
        }

        return []
    }

    private static func canonicalDirectoryPath(_ path: String) -> String {
        guard path.count > 1 else { return path }
        var canonical = path
        while canonical.count > 1 && canonical.hasSuffix("/") {
            canonical.removeLast()
        }
        return canonical
    }

    private static func resolvedDirectoryURL(from url: URL) -> URL {
        let standardized = url.standardizedFileURL
        if standardized.hasDirectoryPath {
            return standardized
        }
        if let resourceValues = try? standardized.resourceValues(forKeys: [.isDirectoryKey]),
           resourceValues.isDirectory == true {
            return standardized
        }
        return standardized.deletingLastPathComponent()
    }

    static func orderedUniqueDirectories(
        from pathURLs: [URL],
        applicationBundleURL: URL = Bundle.main.bundleURL
    ) -> [String] {
        var seen: Set<String> = []
        var directories: [String] = []
        let bundleComponents = canonicalTargetComponents(applicationBundleURL)

        for url in pathURLs {
            guard url.isFileURL else { continue }
            // Launch Services may deliver the running app itself as an open
            // request. Compare the original target before taking a file's
            // parent, and resolve symlinks so aliases into the bundle cannot
            // accidentally suppress session restoration.
            let targetComponents = canonicalTargetComponents(url)
            guard !targetComponents.starts(with: bundleComponents) else { continue }
            let directoryURL = resolvedDirectoryURL(from: url)
            let path = canonicalDirectoryPath(directoryURL.path(percentEncoded: false))
            guard !path.isEmpty else { continue }
            if seen.insert(path).inserted {
                directories.append(path)
            }
        }

        return directories
    }
}

enum TerminalDirectoryOpenTarget: String, CaseIterable {
    case androidStudio
    case antigravity
    case cursor
    case finder
    case ghostty
    case iterm2
    case terminal
    case tower
    case vscode
    case vscodeInline
    case warp
    case windsurf
    case xcode
    case zed

    struct DetectionEnvironment {
        let homeDirectoryPath: String
        let fileExistsAtPath: (String) -> Bool
        let isExecutableFileAtPath: (String) -> Bool
        let applicationPathForName: (String) -> String?

        static let live = DetectionEnvironment(
            homeDirectoryPath: FileManager.default.homeDirectoryForCurrentUser.path,
            fileExistsAtPath: { FileManager.default.fileExists(atPath: $0) },
            isExecutableFileAtPath: { FileManager.default.isExecutableFile(atPath: $0) },
            applicationPathForName: { NSWorkspace.shared.fullPath(forApplication: $0) }
        )
    }

    static var commandPaletteShortcutTargets: [Self] {
        Array(allCases)
    }

    static func availableTargets(in environment: DetectionEnvironment = .live) -> Set<Self> {
        Set(commandPaletteShortcutTargets.filter { $0.isAvailable(in: environment) })
    }

    // C11-196: `availableTargets` probes all fourteen editor targets, and every
    // target that is not found on a candidate path falls back to
    // `NSWorkspace.fullPath(forApplication:)`, a synchronous XPC round trip to
    // `launchservicesd`. The command palette rebuilt this set on every keystroke,
    // so a query in a terminal pane could issue a dozen unbounded LaunchServices
    // waits per character typed on the main thread.
    //
    // The set only changes when the operator installs or removes an editor, so a
    // short TTL is ample. Callers get the previous answer immediately and the
    // recompute happens on a utility queue; only the very first call in a process
    // pays the blocking probe.
    static let availableTargetsCacheTTL: TimeInterval = 60

    static let sharedAvailableTargetsCache = ExpiringValueCache<Set<TerminalDirectoryOpenTarget>>(
        ttl: availableTargetsCacheTTL
    )

    static func availableTargetsCached(
        in environment: DetectionEnvironment = .live,
        cache: ExpiringValueCache<Set<TerminalDirectoryOpenTarget>>? = nil,
        scheduleRefresh: (@escaping () -> Void) -> Void = { work in
            DispatchQueue.global(qos: .utility).async(execute: work)
        }
    ) -> Set<Self> {
        let cache = cache ?? sharedAvailableTargetsCache
        guard cache.peek() != nil else {
            // Cold start: nothing has ever been probed, so block once and seed
            // the cache rather than reporting "no editors installed".
            return cache.value(orCompute: { availableTargets(in: environment) })
        }
        let cached = cache.valueRefreshingInBackground(
            scheduleRefresh: scheduleRefresh,
            refresh: { availableTargets(in: environment) }
        )
        return cached ?? availableTargets(in: environment)
    }

    var commandPaletteCommandId: String {
        "palette.terminalOpenDirectory.\(rawValue)"
    }

    var commandPaletteTitle: String {
        switch self {
        case .androidStudio:
            return String(localized: "menu.openInAndroidStudio", defaultValue: "Open Current Directory in Android Studio")
        case .antigravity:
            return String(localized: "menu.openInAntigravity", defaultValue: "Open Current Directory in Antigravity")
        case .cursor:
            return String(localized: "menu.openInCursor", defaultValue: "Open Current Directory in Cursor")
        case .finder:
            return String(localized: "menu.openInFinder", defaultValue: "Open Current Directory in Finder")
        case .ghostty:
            return String(localized: "menu.openInGhostty", defaultValue: "Open Current Directory in Ghostty")
        case .iterm2:
            return String(localized: "menu.openInITerm2", defaultValue: "Open Current Directory in iTerm2")
        case .terminal:
            return String(localized: "menu.openInTerminal", defaultValue: "Open Current Directory in Terminal")
        case .tower:
            return String(localized: "menu.openInTower", defaultValue: "Open Current Directory in Tower")
        case .vscode:
            return String(localized: "menu.openInVSCodeDesktop", defaultValue: "Open Current Directory in VS Code")
        case .vscodeInline:
            return String(localized: "menu.openInVSCode", defaultValue: "Open Current Directory in VS Code (Inline)")
        case .warp:
            return String(localized: "menu.openInWarp", defaultValue: "Open Current Directory in Warp")
        case .windsurf:
            return String(localized: "menu.openInWindsurf", defaultValue: "Open Current Directory in Windsurf")
        case .xcode:
            return String(localized: "menu.openInXcode", defaultValue: "Open Current Directory in Xcode")
        case .zed:
            return String(localized: "menu.openInZed", defaultValue: "Open Current Directory in Zed")
        }
    }

    var commandPaletteKeywords: [String] {
        let common = ["terminal", "directory", "open", "ide"]
        switch self {
        case .androidStudio:
            return common + ["android", "studio"]
        case .antigravity:
            return common + ["antigravity"]
        case .cursor:
            return common + ["cursor"]
        case .finder:
            return common + ["finder", "file", "manager", "reveal"]
        case .ghostty:
            return common + ["ghostty", "terminal", "shell"]
        case .iterm2:
            return common + ["iterm", "iterm2", "terminal", "shell"]
        case .terminal:
            return common + ["terminal", "shell"]
        case .tower:
            return common + ["tower", "git", "client"]
        case .vscode:
            return common + ["vs", "code", "visual", "studio", "desktop", "app"]
        case .vscodeInline:
            return common + ["vs", "code", "visual", "studio", "inline", "browser", "serve-web"]
        case .warp:
            return common + ["warp", "terminal", "shell"]
        case .windsurf:
            return common + ["windsurf"]
        case .xcode:
            return common + ["xcode", "apple"]
        case .zed:
            return common + ["zed"]
        }
    }

    func isAvailable(in environment: DetectionEnvironment = .live) -> Bool {
        guard let applicationPath = applicationPath(in: environment) else { return false }
        guard self == .vscodeInline else { return true }
        return VSCodeCLILaunchConfigurationBuilder.launchConfiguration(
            vscodeApplicationURL: URL(fileURLWithPath: applicationPath, isDirectory: true),
            isExecutableAtPath: environment.isExecutableFileAtPath
        ) != nil
    }

    func applicationURL(in environment: DetectionEnvironment = .live) -> URL? {
        guard let path = applicationPath(in: environment) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func applicationPath(in environment: DetectionEnvironment) -> String? {
        for path in expandedCandidatePaths(in: environment) where environment.fileExistsAtPath(path) {
            return path
        }

        // Fall back to LaunchServices so apps outside the standard bundle paths
        // still appear in the command palette.
        for applicationName in applicationSearchNames {
            guard let resolvedPath = environment.applicationPathForName(applicationName),
                  environment.fileExistsAtPath(resolvedPath) else {
                continue
            }
            return resolvedPath
        }

        return nil
    }

    private func expandedCandidatePaths(in environment: DetectionEnvironment) -> [String] {
        let globalPrefix = "/Applications/"
        let userPrefix = "\(environment.homeDirectoryPath)/Applications/"
        var expanded: [String] = []

        for candidate in applicationBundlePathCandidates {
            expanded.append(candidate)
            if candidate.hasPrefix(globalPrefix) {
                let suffix = String(candidate.dropFirst(globalPrefix.count))
                expanded.append(userPrefix + suffix)
            }
        }

        return uniquePreservingOrder(expanded)
    }

    private var applicationSearchNames: [String] {
        uniquePreservingOrder(
            applicationBundlePathCandidates.map {
                URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
            }
        )
    }

    private var applicationBundlePathCandidates: [String] {
        switch self {
        case .androidStudio:
            return ["/Applications/Android Studio.app"]
        case .antigravity:
            return ["/Applications/Antigravity.app"]
        case .cursor:
            return [
                "/Applications/Cursor.app",
                "/Applications/Cursor Preview.app",
                "/Applications/Cursor Nightly.app",
            ]
        case .finder:
            return ["/System/Library/CoreServices/Finder.app"]
        case .ghostty:
            return ["/Applications/Ghostty.app"]
        case .iterm2:
            return [
                "/Applications/iTerm.app",
                "/Applications/iTerm2.app",
            ]
        case .terminal:
            return ["/System/Applications/Utilities/Terminal.app"]
        case .tower:
            return ["/Applications/Tower.app"]
        case .vscode:
            return [
                "/Applications/Visual Studio Code.app",
                "/Applications/Code.app",
            ]
        case .vscodeInline:
            return [
                "/Applications/Visual Studio Code.app",
                "/Applications/Code.app",
            ]
        case .warp:
            return ["/Applications/Warp.app"]
        case .windsurf:
            return ["/Applications/Windsurf.app"]
        case .xcode:
            return ["/Applications/Xcode.app"]
        case .zed:
            return [
                "/Applications/Zed.app",
                "/Applications/Zed Preview.app",
                "/Applications/Zed Nightly.app",
            ]
        }
    }

    private func uniquePreservingOrder(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        var deduped: [String] = []
        for path in paths where seen.insert(path).inserted {
            deduped.append(path)
        }
        return deduped
    }
}

enum VSCodeServeWebURLBuilder {
    static func extractWebUIURL(from output: String) -> URL? {
        let prefix = "Web UI available at "
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            guard let range = line.range(of: prefix) else { continue }
            let rawURL = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawURL.isEmpty, let url = URL(string: rawURL) else { continue }
            return url
        }
        return nil
    }

    static func openFolderURL(baseWebUIURL: URL, directoryPath: String) -> URL? {
        var components = URLComponents(url: baseWebUIURL, resolvingAgainstBaseURL: false)
        var queryItems = components?.queryItems ?? []
        queryItems.removeAll { $0.name == "folder" }
        queryItems.append(URLQueryItem(name: "folder", value: directoryPath))
        components?.queryItems = queryItems
        return components?.url
    }
}

struct VSCodeCLILaunchConfiguration {
    let executableURL: URL
    let argumentsPrefix: [String]
    let environment: [String: String]
}

enum VSCodeCLILaunchConfigurationBuilder {
    static func launchConfiguration(
        vscodeApplicationURL: URL,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        isExecutableAtPath: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> VSCodeCLILaunchConfiguration? {
        let contentsURL = vscodeApplicationURL.appendingPathComponent("Contents", isDirectory: true)
        let codeTunnelURL = contentsURL.appendingPathComponent("Resources/app/bin/code-tunnel", isDirectory: false)
        guard isExecutableAtPath(codeTunnelURL.path) else { return nil }

        var environment = baseEnvironment
        environment["ELECTRON_RUN_AS_NODE"] = "1"
        environment.removeValue(forKey: "VSCODE_NODE_OPTIONS")
        environment.removeValue(forKey: "VSCODE_NODE_REPL_EXTERNAL_MODULE")
        if let nodeOptions = environment["NODE_OPTIONS"] {
            environment["VSCODE_NODE_OPTIONS"] = nodeOptions
        }
        if let nodeReplExternalModule = environment["NODE_REPL_EXTERNAL_MODULE"] {
            environment["VSCODE_NODE_REPL_EXTERNAL_MODULE"] = nodeReplExternalModule
        }
        environment.removeValue(forKey: "NODE_OPTIONS")
        environment.removeValue(forKey: "NODE_REPL_EXTERNAL_MODULE")

        return VSCodeCLILaunchConfiguration(
            executableURL: codeTunnelURL,
            argumentsPrefix: [],
            environment: environment
        )
    }
}

final class VSCodeServeWebController {
    static let shared = VSCodeServeWebController()
    private static let serveWebStartupTimeoutSeconds: TimeInterval = 60

    private let queue = DispatchQueue(label: "cmux.vscode.serveWeb")
    private let launchQueue = DispatchQueue(label: "cmux.vscode.serveWeb.launch")
    private let launchProcessOverride: ((URL, UInt64) -> (process: Process, url: URL)?)?
    private var serveWebProcess: Process?
    private var launchingProcess: Process?
    private var connectionTokenFilesByProcessID: [ObjectIdentifier: URL] = [:]
    private var serveWebURL: URL?
    private var pendingCompletions: [(generation: UInt64, completion: (URL?) -> Void)] = []
    private var isLaunching = false
    private var activeLaunchGeneration: UInt64?
    private var lifecycleGeneration: UInt64 = 0
#if DEBUG
    private var testingTrackedProcesses: [Process] = []
#endif

    private init(launchProcessOverride: ((URL, UInt64) -> (process: Process, url: URL)?)? = nil) {
        self.launchProcessOverride = launchProcessOverride
    }

#if DEBUG
    static func makeForTesting(
        launchProcessOverride: @escaping (URL, UInt64) -> (process: Process, url: URL)?
    ) -> VSCodeServeWebController {
        VSCodeServeWebController(launchProcessOverride: launchProcessOverride)
    }

    func trackConnectionTokenFileForTesting(
        _ connectionTokenFileURL: URL,
        setAsLaunchingProcess: Bool = false,
        setAsServeWebProcess: Bool = false
    ) {
        let process = Process()
        queue.sync {
            if setAsLaunchingProcess {
                self.launchingProcess = process
            }
            if setAsServeWebProcess {
                self.serveWebProcess = process
            }
            if !setAsLaunchingProcess && !setAsServeWebProcess {
                self.testingTrackedProcesses.append(process)
            }
            self.connectionTokenFilesByProcessID[ObjectIdentifier(process)] = connectionTokenFileURL
        }
    }
#endif

    func ensureServeWebURL(vscodeApplicationURL: URL, completion: @escaping (URL?) -> Void) {
        queue.async {
            if let process = self.serveWebProcess,
               process.isRunning,
               let url = self.serveWebURL {
                DispatchQueue.main.async {
                    completion(url)
                }
                return
            }

            let completionGeneration = self.lifecycleGeneration
            self.pendingCompletions.append((generation: completionGeneration, completion: completion))
            guard !self.isLaunching else { return }

            self.isLaunching = true
            let launchGeneration = completionGeneration
            self.activeLaunchGeneration = launchGeneration

            self.launchQueue.async {
                let shouldLaunch = self.queue.sync {
                    self.lifecycleGeneration == launchGeneration
                }
                guard shouldLaunch else {
                    self.queue.async {
                        guard self.activeLaunchGeneration == launchGeneration else { return }
                        self.isLaunching = false
                        self.activeLaunchGeneration = nil
                    }
                    return
                }
                let launchResult = self.launchServeWebProcess(
                    vscodeApplicationURL: vscodeApplicationURL,
                    expectedGeneration: launchGeneration
                )
                self.queue.async {
                    guard self.activeLaunchGeneration == launchGeneration else {
                        if let process = launchResult?.process, process.isRunning {
                            process.terminate()
                        }
                        return
                    }
                    self.isLaunching = false
                    self.activeLaunchGeneration = nil

                    guard self.lifecycleGeneration == launchGeneration else {
                        if let launchedProcess = launchResult?.process,
                           self.launchingProcess === launchedProcess {
                            self.launchingProcess = nil
                        }
                        if let process = launchResult?.process, process.isRunning {
                            process.terminate()
                        }
                        return
                    }

                    if let launchResult {
                        self.launchingProcess = nil
                        self.serveWebProcess = launchResult.process
                        self.serveWebURL = launchResult.url
                    } else {
                        self.launchingProcess = nil
                        self.serveWebProcess = nil
                        self.serveWebURL = nil
                    }

                    var completions: [(URL?) -> Void] = []
                    var remaining: [(generation: UInt64, completion: (URL?) -> Void)] = []
                    for pending in self.pendingCompletions {
                        if pending.generation == launchGeneration {
                            completions.append(pending.completion)
                        } else {
                            remaining.append(pending)
                        }
                    }
                    self.pendingCompletions = remaining
                    let resolvedURL = self.serveWebURL
                    DispatchQueue.main.async {
                        completions.forEach { $0(resolvedURL) }
                    }
                }
            }
        }
    }

    func stop() {
        let (processes, tokenFileURLs, completions): ([Process], [URL], [(URL?) -> Void]) = queue.sync {
            self.lifecycleGeneration &+= 1
            self.isLaunching = false
            self.activeLaunchGeneration = nil
            var processes: [Process] = []
            if let process = self.serveWebProcess {
                processes.append(process)
            }
            if let process = self.launchingProcess,
               !processes.contains(where: { $0 === process }) {
                processes.append(process)
            }
            self.serveWebProcess = nil
            self.launchingProcess = nil
#if DEBUG
            self.testingTrackedProcesses.removeAll()
#endif
            var tokenFileURLs = processes.compactMap {
                self.connectionTokenFilesByProcessID.removeValue(forKey: ObjectIdentifier($0))
            }
            tokenFileURLs.append(contentsOf: self.connectionTokenFilesByProcessID.values)
            self.connectionTokenFilesByProcessID.removeAll()
            self.serveWebURL = nil
            let completions = self.pendingCompletions.map(\.completion)
            self.pendingCompletions.removeAll()
            return (processes, tokenFileURLs, completions)
        }

        for tokenFileURL in tokenFileURLs {
            Self.removeConnectionTokenFile(at: tokenFileURL)
        }

        for process in processes where process.isRunning {
            process.terminate()
        }

        if !completions.isEmpty {
            DispatchQueue.main.async {
                completions.forEach { $0(nil) }
            }
        }
    }

    func restart(vscodeApplicationURL: URL, completion: @escaping (URL?) -> Void) {
        stop()
        ensureServeWebURL(vscodeApplicationURL: vscodeApplicationURL, completion: completion)
    }

    private func launchServeWebProcess(
        vscodeApplicationURL: URL,
        expectedGeneration: UInt64
    ) -> (process: Process, url: URL)? {
        if let launchProcessOverride {
            return launchProcessOverride(vscodeApplicationURL, expectedGeneration)
        }

        guard let launchConfiguration = VSCodeCLILaunchConfigurationBuilder.launchConfiguration(
            vscodeApplicationURL: vscodeApplicationURL
        ) else { return nil }

        guard let connectionTokenFileURL = Self.makeConnectionTokenFile() else {
            return nil
        }

        let process = Process()
        process.executableURL = launchConfiguration.executableURL
        process.arguments = launchConfiguration.argumentsPrefix + [
            "serve-web",
            "--accept-server-license-terms",
            "--host", "127.0.0.1",
            "--port", "0",
            "--connection-token-file", connectionTokenFileURL.path,
        ]
        process.environment = launchConfiguration.environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let collector = ServeWebOutputCollector()
        let outputReader: (FileHandle) -> Void = { fileHandle in
            let data = fileHandle.availableData
            guard !data.isEmpty else { return }
            collector.append(data)
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = outputReader
        stderrPipe.fileHandleForReading.readabilityHandler = outputReader

        process.terminationHandler = { [weak self] terminatedProcess in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            Self.drainAvailableOutput(from: stdoutPipe.fileHandleForReading, collector: collector)
            Self.drainAvailableOutput(from: stderrPipe.fileHandleForReading, collector: collector)
            collector.markProcessExited()
            self?.queue.async {
                guard let self else { return }
                if self.launchingProcess === terminatedProcess {
                    self.launchingProcess = nil
                }
                if self.serveWebProcess === terminatedProcess {
                    self.serveWebProcess = nil
                    self.serveWebURL = nil
                }
                if let tokenFileURL = self.connectionTokenFilesByProcessID.removeValue(
                    forKey: ObjectIdentifier(terminatedProcess)
                ) {
                    Self.removeConnectionTokenFile(at: tokenFileURL)
                }
            }
        }

        let didStart: Bool = queue.sync {
            guard self.lifecycleGeneration == expectedGeneration,
                  self.activeLaunchGeneration == expectedGeneration else {
                return false
            }
            self.launchingProcess = process
            self.connectionTokenFilesByProcessID[ObjectIdentifier(process)] = connectionTokenFileURL
            do {
                try process.run()
                return true
            } catch {
                if self.launchingProcess === process {
                    self.launchingProcess = nil
                }
                if let tokenFileURL = self.connectionTokenFilesByProcessID.removeValue(
                    forKey: ObjectIdentifier(process)
                ) {
                    Self.removeConnectionTokenFile(at: tokenFileURL)
                }
                return false
            }
        }
        guard didStart else {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            Self.removeConnectionTokenFile(at: connectionTokenFileURL)
            return nil
        }

        guard collector.waitForURL(timeoutSeconds: Self.serveWebStartupTimeoutSeconds),
              let serveWebURL = collector.webUIURL else {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            if process.isRunning {
                process.terminate()
            } else {
                queue.sync {
                    if self.launchingProcess === process {
                        self.launchingProcess = nil
                    }
                    if self.serveWebProcess === process {
                        self.serveWebProcess = nil
                        self.serveWebURL = nil
                    }
                    if let tokenFileURL = self.connectionTokenFilesByProcessID.removeValue(
                        forKey: ObjectIdentifier(process)
                    ) {
                        Self.removeConnectionTokenFile(at: tokenFileURL)
                    }
                }
            }
            return nil
        }

        return (process, serveWebURL)
    }

    private static func drainAvailableOutput(from fileHandle: FileHandle, collector: ServeWebOutputCollector) {
        while true {
            let data = fileHandle.availableData
            guard !data.isEmpty else { return }
            collector.append(data)
        }
    }

    private static func randomConnectionToken() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    private static func makeConnectionTokenFile() -> URL? {
        let token = randomConnectionToken()
        let tokenFileName = "cmux-vscode-token-\(UUID().uuidString)"
        let tokenFileURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent(tokenFileName, isDirectory: false)
        guard let tokenData = token.data(using: .utf8) else { return nil }

        let fileDescriptor = open(tokenFileURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fileDescriptor >= 0 else { return nil }
        defer { _ = close(fileDescriptor) }

        let wroteAllBytes = tokenData.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return false }
            return write(fileDescriptor, baseAddress, rawBuffer.count) == rawBuffer.count
        }
        guard wroteAllBytes else {
            removeConnectionTokenFile(at: tokenFileURL)
            return nil
        }

        return tokenFileURL
    }

    private static func removeConnectionTokenFile(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

final class ServeWebOutputCollector {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var outputBuffer = ""
    private var resolvedURL: URL?
    private var didSignal = false

    var webUIURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return resolvedURL
    }

    func append(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard resolvedURL == nil else { return }
        outputBuffer.append(text)
        while let newlineIndex = outputBuffer.firstIndex(where: \.isNewline) {
            let line = String(outputBuffer[..<newlineIndex])
            outputBuffer.removeSubrange(...newlineIndex)
            guard let parsedURL = VSCodeServeWebURLBuilder.extractWebUIURL(from: line) else {
                continue
            }
            resolvedURL = parsedURL
            outputBuffer.removeAll(keepingCapacity: false)
            if !didSignal {
                didSignal = true
                semaphore.signal()
            }
            return
        }
    }

    func markProcessExited() {
        lock.lock()
        defer { lock.unlock() }
        if resolvedURL == nil, !outputBuffer.isEmpty,
           let parsedURL = VSCodeServeWebURLBuilder.extractWebUIURL(from: outputBuffer) {
            resolvedURL = parsedURL
            outputBuffer.removeAll(keepingCapacity: false)
        }
        guard !didSignal else { return }
        didSignal = true
        semaphore.signal()
    }

    func waitForURL(timeoutSeconds: TimeInterval) -> Bool {
        if webUIURL != nil { return true }
        _ = semaphore.wait(timeout: .now() + timeoutSeconds)
        return webUIURL != nil
    }
}

enum WorkspaceShortcutMapper {
    /// Maps Cmd+digit workspace shortcuts to a zero-based workspace index.
    /// Cmd+1...Cmd+8 target fixed indices; Cmd+9 always targets the last workspace.
    static func workspaceIndex(forCommandDigit digit: Int, workspaceCount: Int) -> Int? {
        guard workspaceCount > 0 else { return nil }
        guard (1...9).contains(digit) else { return nil }

        if digit == 9 {
            return workspaceCount - 1
        }

        let index = digit - 1
        return index < workspaceCount ? index : nil
    }

    /// Returns the primary Cmd+digit badge to display for a workspace row.
    /// Picks the lowest digit that maps to that row index.
    static func commandDigitForWorkspace(at index: Int, workspaceCount: Int) -> Int? {
        guard index >= 0 && index < workspaceCount else { return nil }
        for digit in 1...9 {
            if workspaceIndex(forCommandDigit: digit, workspaceCount: workspaceCount) == index {
                return digit
            }
        }
        return nil
    }
}

struct CmuxCLIPathInstaller {
    struct InstallOutcome {
        let usedAdministratorPrivileges: Bool
        let destinationURL: URL
        let sourceURL: URL
    }

    struct UninstallOutcome {
        let usedAdministratorPrivileges: Bool
        let destinationURL: URL
        let removedExistingEntry: Bool
    }

    enum InstallerError: LocalizedError {
        case bundledCLIMissing(expectedPath: String)
        case destinationParentNotDirectory(path: String)
        case destinationIsDirectory(path: String)
        case destinationNotOwnedByC11(path: String, currentTarget: String?)
        case installVerificationFailed(path: String)
        case uninstallVerificationFailed(path: String)
        case privilegedCommandFailed(message: String)

        var errorDescription: String? {
            switch self {
            case .bundledCLIMissing(let expectedPath):
                return "Bundled c11 CLI was not found at \(expectedPath)."
            case .destinationParentNotDirectory(let path):
                return "Expected \(path) to be a directory."
            case .destinationIsDirectory(let path):
                return "\(path) is a directory. Remove or rename it and try again."
            case .destinationNotOwnedByC11(let path, let currentTarget):
                if let currentTarget {
                    return "\(path) already exists and points at \(currentTarget). Remove it manually if you want c11 to replace it."
                }
                return "\(path) already exists and was not created by c11. Remove it manually if you want c11 to replace it."
            case .installVerificationFailed(let path):
                return "Installed symlink at \(path) did not point to the bundled c11 CLI."
            case .uninstallVerificationFailed(let path):
                return "Failed to remove \(path)."
            case .privilegedCommandFailed(let message):
                return "Administrator action failed: \(message)"
            }
        }
    }

    typealias PrivilegedInstallHandler = (_ sourceURL: URL, _ destinationURL: URL) throws -> Void
    typealias PrivilegedUninstallHandler = (_ destinationURL: URL) throws -> Void

    let fileManager: FileManager
    let destinationURL: URL
    private let bundledCLIURLProvider: () -> URL?
    private let expectedBundledCLIPath: String
    private let privilegedInstaller: PrivilegedInstallHandler
    private let privilegedUninstaller: PrivilegedUninstallHandler

    init(
        fileManager: FileManager = .default,
        destinationURL: URL = URL(fileURLWithPath: "/usr/local/bin/c11"),
        bundledCLIURLProvider: @escaping () -> URL? = {
            CmuxCLIPathInstaller.defaultBundledCLIURL()
        },
        expectedBundledCLIPath: String = CmuxCLIPathInstaller.defaultBundledCLIExpectedPath(),
        privilegedInstaller: PrivilegedInstallHandler? = nil,
        privilegedUninstaller: PrivilegedUninstallHandler? = nil
    ) {
        self.fileManager = fileManager
        self.destinationURL = destinationURL
        self.bundledCLIURLProvider = bundledCLIURLProvider
        self.expectedBundledCLIPath = expectedBundledCLIPath
        self.privilegedInstaller = privilegedInstaller ?? Self.installWithAdministratorPrivileges(sourceURL:destinationURL:)
        self.privilegedUninstaller = privilegedUninstaller ?? Self.uninstallWithAdministratorPrivileges(destinationURL:)
    }

    var destinationPath: String {
        destinationURL.path
    }

    func install() throws -> InstallOutcome {
        let sourceURL = try resolveBundledCLIURL()
        try ensureDestinationIsClaimable(expectedSourceURL: sourceURL)
        do {
            try installWithoutAdministratorPrivileges(sourceURL: sourceURL)
            return InstallOutcome(
                usedAdministratorPrivileges: false,
                destinationURL: destinationURL,
                sourceURL: sourceURL
            )
        } catch {
            guard Self.isPermissionDenied(error) else { throw error }
            try ensureDestinationIsNotDirectory()
            try privilegedInstaller(sourceURL, destinationURL)
            try verifyInstalledSymlinkTarget(sourceURL: sourceURL)
            return InstallOutcome(
                usedAdministratorPrivileges: true,
                destinationURL: destinationURL,
                sourceURL: sourceURL
            )
        }
    }

    func uninstall() throws -> UninstallOutcome {
        try ensureDestinationIsRemovable()
        do {
            let removedExistingEntry = try uninstallWithoutAdministratorPrivileges()
            return UninstallOutcome(
                usedAdministratorPrivileges: false,
                destinationURL: destinationURL,
                removedExistingEntry: removedExistingEntry
            )
        } catch {
            guard Self.isPermissionDenied(error) else { throw error }
            try ensureDestinationIsNotDirectory()
            let removedExistingEntry = destinationEntryExists()
            try privilegedUninstaller(destinationURL)
            if destinationEntryExists() {
                throw InstallerError.uninstallVerificationFailed(path: destinationURL.path)
            }
            return UninstallOutcome(
                usedAdministratorPrivileges: true,
                destinationURL: destinationURL,
                removedExistingEntry: removedExistingEntry
            )
        }
    }

    /// Refuse to overwrite an existing destination entry unless it's a c11-owned symlink
    /// pointing at our bundled CLI (either the current bundle or a prior c11.app location
    /// whose `bin/c11` file no longer resolves — dangling c11 symlinks count as claimable
    /// so re-install fixes them).
    private func ensureDestinationIsClaimable(expectedSourceURL: URL) throws {
        guard destinationEntryExists() else { return }
        if let installedTargetURL = symlinkDestinationURL() {
            if installedTargetURL == expectedSourceURL.standardizedFileURL {
                return
            }
            throw InstallerError.destinationNotOwnedByC11(
                path: destinationURL.path,
                currentTarget: installedTargetURL.path
            )
        }
        // Entry exists but doesn't resolve as a symlink to an existing file.
        // Either it's a regular file/directory (not c11-owned) or a dangling symlink.
        // Inspect raw symlink target: dangling c11 links look like ".../c11.app/.../bin/c11".
        if let rawTargetPath = try? fileManager.destinationOfSymbolicLink(atPath: destinationURL.path),
           looksLikeC11CLISymlink(rawTargetPath: rawTargetPath) {
            return
        }
        let currentTarget = (try? fileManager.destinationOfSymbolicLink(atPath: destinationURL.path))
        throw InstallerError.destinationNotOwnedByC11(
            path: destinationURL.path,
            currentTarget: currentTarget
        )
    }

    /// Refuse to remove a destination that isn't c11-owned. Resolves dangling c11 symlinks
    /// (from a moved or replaced app bundle) by raw-path inspection so they can still be
    /// cleaned up via uninstall.
    private func ensureDestinationIsRemovable() throws {
        guard destinationEntryExists() else { return }
        if let installedTargetURL = symlinkDestinationURL(),
           let sourceURL = bundledCLIURLProvider()?.standardizedFileURL,
           installedTargetURL == sourceURL {
            return
        }
        if let rawTargetPath = try? fileManager.destinationOfSymbolicLink(atPath: destinationURL.path),
           looksLikeC11CLISymlink(rawTargetPath: rawTargetPath) {
            return
        }
        let currentTarget = (try? fileManager.destinationOfSymbolicLink(atPath: destinationURL.path))
        throw InstallerError.destinationNotOwnedByC11(
            path: destinationURL.path,
            currentTarget: currentTarget
        )
    }

    /// A symlink target shaped like `.../c11.app/Contents/Resources/bin/c11` is assumed
    /// to have been written by a prior c11 install; safe to replace or remove even if
    /// the bundle it points at no longer exists (app moved or deleted).
    private func looksLikeC11CLISymlink(rawTargetPath: String) -> Bool {
        C11Identity.claimsCLISymlink(rawTargetPath: rawTargetPath)
    }

    func isInstalled() -> Bool {
        guard let sourceURL = bundledCLIURLProvider()?.standardizedFileURL else { return false }
        guard let installedTargetURL = symlinkDestinationURL() else { return false }
        return installedTargetURL == sourceURL
    }

    private func resolveBundledCLIURL() throws -> URL {
        guard let sourceURL = bundledCLIURLProvider()?.standardizedFileURL else {
            throw InstallerError.bundledCLIMissing(expectedPath: expectedBundledCLIPath)
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            throw InstallerError.bundledCLIMissing(expectedPath: sourceURL.path)
        }
        return sourceURL
    }

    private func installWithoutAdministratorPrivileges(sourceURL: URL) throws {
        try ensureDestinationParentDirectoryExists()
        try ensureDestinationIsNotDirectory()
        if destinationEntryExists() {
            try fileManager.removeItem(at: destinationURL)
        }
        try fileManager.createSymbolicLink(at: destinationURL, withDestinationURL: sourceURL)
        try verifyInstalledSymlinkTarget(sourceURL: sourceURL)
    }

    @discardableResult
    private func uninstallWithoutAdministratorPrivileges() throws -> Bool {
        try ensureDestinationIsNotDirectory()
        let existed = destinationEntryExists()
        if existed {
            try fileManager.removeItem(at: destinationURL)
        }
        if destinationEntryExists() {
            throw InstallerError.uninstallVerificationFailed(path: destinationURL.path)
        }
        return existed
    }

    /// Check if the destination path has any filesystem entry (including dangling symlinks).
    /// `FileManager.fileExists` follows symlinks, so a dangling symlink returns false.
    private func destinationEntryExists() -> Bool {
        (try? fileManager.attributesOfItem(atPath: destinationURL.path)) != nil
    }

    private func verifyInstalledSymlinkTarget(sourceURL: URL) throws {
        guard let installedTargetURL = symlinkDestinationURL(),
              installedTargetURL == sourceURL.standardizedFileURL else {
            throw InstallerError.installVerificationFailed(path: destinationURL.path)
        }
    }

    private func symlinkDestinationURL() -> URL? {
        guard fileManager.fileExists(atPath: destinationURL.path) else { return nil }
        guard let destinationPath = try? fileManager.destinationOfSymbolicLink(atPath: destinationURL.path) else {
            return nil
        }
        return URL(
            fileURLWithPath: destinationPath,
            relativeTo: destinationURL.deletingLastPathComponent()
        ).standardizedFileURL
    }

    private func ensureDestinationParentDirectoryExists() throws {
        let parentURL = destinationURL.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: parentURL.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw InstallerError.destinationParentNotDirectory(path: parentURL.path)
            }
            return
        }
        try fileManager.createDirectory(at: parentURL, withIntermediateDirectories: true)
    }

    private func ensureDestinationIsNotDirectory() throws {
        guard let values = try resourceValuesIfFileExists(
            at: destinationURL,
            keys: [.isDirectoryKey, .isSymbolicLinkKey]
        ) else {
            return
        }

        if values.isDirectory == true, values.isSymbolicLink != true {
            throw InstallerError.destinationIsDirectory(path: destinationURL.path)
        }
    }

    private func resourceValuesIfFileExists(
        at url: URL,
        keys: Set<URLResourceKey>
    ) throws -> URLResourceValues? {
        do {
            return try url.resourceValues(forKeys: keys)
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
                return nil
            }
            if nsError.domain == NSPOSIXErrorDomain,
               POSIXErrorCode(rawValue: Int32(nsError.code)) == .ENOENT {
                return nil
            }
            throw error
        }
    }

    private static func defaultBundledCLIURL(bundle: Bundle = .main) -> URL? {
        bundle.resourceURL?.appendingPathComponent("bin/c11", isDirectory: false)
    }

    private static func defaultBundledCLIExpectedPath(bundle: Bundle = .main) -> String {
        bundle.bundleURL
            .appendingPathComponent("Contents/Resources/bin/c11", isDirectory: false)
            .path
    }

    private static func installWithAdministratorPrivileges(sourceURL: URL, destinationURL: URL) throws {
        let destinationPath = destinationURL.path
        let parentPath = destinationURL.deletingLastPathComponent().path
        let command = "/bin/mkdir -p \(shellQuoted(parentPath)) && " +
            "/bin/rm -f \(shellQuoted(destinationPath)) && " +
            "/bin/ln -s \(shellQuoted(sourceURL.path)) \(shellQuoted(destinationPath))"
        try runPrivilegedShellCommand(command)
    }

    private static func uninstallWithAdministratorPrivileges(destinationURL: URL) throws {
        let command = "/bin/rm -f \(shellQuoted(destinationURL.path))"
        try runPrivilegedShellCommand(command)
    }

    private static func runPrivilegedShellCommand(_ command: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "on run argv",
            "-e", "do shell script (item 1 of argv) with administrator privileges",
            "-e", "end run",
            command
        ]
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0 else {
            let stderrText = String(
                data: stderr.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let stdoutText = String(
                data: stdout.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            )?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let details = stderrText.isEmpty ? stdoutText : stderrText
            let message = details.isEmpty
                ? "osascript exited with status \(process.terminationStatus)."
                : details
            throw InstallerError.privilegedCommandFailed(message: message)
        }
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func isPermissionDenied(_ error: Error) -> Bool {
        isPermissionDenied(error as NSError)
    }

    private static func isPermissionDenied(_ error: NSError) -> Bool {
        if error.domain == NSPOSIXErrorDomain,
           let code = POSIXErrorCode(rawValue: Int32(error.code)),
           code == .EACCES || code == .EPERM || code == .EROFS {
            return true
        }

        if error.domain == NSCocoaErrorDomain {
            switch error.code {
            case NSFileWriteNoPermissionError, NSFileReadNoPermissionError, NSFileWriteVolumeReadOnlyError:
                return true
            default:
                break
            }
        }

        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isPermissionDenied(underlying)
        }

        return false
    }
}

private extension NSScreen {
    var cmuxDisplayID: UInt32? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let value = deviceDescription[key] as? NSNumber else { return nil }
        return value.uint32Value
    }
}

func browserOmnibarSelectionDeltaForCommandNavigation(
    hasFocusedAddressBar: Bool,
    flags: NSEvent.ModifierFlags,
    chars: String
) -> Int? {
    guard hasFocusedAddressBar else { return nil }
    let normalizedFlags = browserOmnibarNormalizedModifierFlags(flags)
    let isCommandOrControlOnly = normalizedFlags == [.command] || normalizedFlags == [.control]
    guard isCommandOrControlOnly else { return nil }
    if chars == "n" { return 1 }
    if chars == "p" { return -1 }
    return nil
}

func browserOmnibarSelectionDeltaForArrowNavigation(
    hasFocusedAddressBar: Bool,
    flags: NSEvent.ModifierFlags,
    keyCode: UInt16
) -> Int? {
    guard hasFocusedAddressBar else { return nil }
    let normalizedFlags = browserOmnibarNormalizedModifierFlags(flags)
    guard normalizedFlags == [] else { return nil }
    switch keyCode {
    case 125: return 1
    case 126: return -1
    default: return nil
    }
}

func browserOmnibarNormalizedModifierFlags(_ flags: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
    flags
        .intersection(.deviceIndependentFlagsMask)
        .subtracting([.numericPad, .function, .capsLock])
}

func browserOmnibarShouldSubmitOnReturn(flags: NSEvent.ModifierFlags) -> Bool {
    let normalizedFlags = browserOmnibarNormalizedModifierFlags(flags)
    return normalizedFlags == [] || normalizedFlags == [.shift]
}

func shouldDispatchBrowserReturnViaFirstResponderKeyDown(
    keyCode: UInt16,
    firstResponderIsBrowser: Bool,
    flags: NSEvent.ModifierFlags
) -> Bool {
    guard firstResponderIsBrowser else { return false }
    guard keyCode == 36 || keyCode == 76 else { return false }
    // Keep browser Return forwarding narrow: only plain/Shift Return should be
    // treated as submit-intent. Command-modified Return is reserved for app shortcuts
    // like Toggle Pane Zoom (Cmd+Shift+Enter).
    return browserOmnibarShouldSubmitOnReturn(flags: flags)
}

func shouldToggleMainWindowFullScreenForCommandControlFShortcut(
    flags: NSEvent.ModifierFlags,
    chars: String,
    keyCode: UInt16,
    layoutCharacterProvider: (UInt16, NSEvent.ModifierFlags) -> String? = KeyboardLayout.character(forKeyCode:modifierFlags:)
) -> Bool {
    let normalizedFlags = flags
        .intersection(.deviceIndependentFlagsMask)
        .subtracting([.numericPad, .function, .capsLock])
    guard normalizedFlags == [.command, .control] else { return false }
    let normalizedChars = chars.lowercased()
    if normalizedChars == "f" {
        return true
    }
    let charsAreControlSequence = !normalizedChars.isEmpty
        && normalizedChars.unicodeScalars.allSatisfy { CharacterSet.controlCharacters.contains($0) }
    if !normalizedChars.isEmpty && !charsAreControlSequence {
        return false
    }

    // Fallback to layout translation only when characters are unavailable (for
    // synthetic/key-equivalent paths that can report an empty string).
    if let translatedCharacter = layoutCharacterProvider(keyCode, flags), !translatedCharacter.isEmpty {
        return translatedCharacter == "f"
    }

    // Keep ANSI fallback as a final safety net when layout translation is unavailable.
    return keyCode == 3
}

func commandPaletteSelectionDeltaForKeyboardNavigation(
    flags: NSEvent.ModifierFlags,
    chars: String,
    keyCode: UInt16
) -> Int? {
    let normalizedFlags = flags
        .intersection(.deviceIndependentFlagsMask)
        .subtracting([.numericPad, .function])
    let normalizedChars = chars.lowercased()

    if normalizedFlags == [] {
        switch keyCode {
        case 125: return 1    // Down arrow
        case 126: return -1   // Up arrow
        default: break
        }
    }

    if normalizedFlags == [.control] {
        // Control modifiers can surface as either printable chars or ASCII control chars.
        if keyCode == 45 || normalizedChars == "n" || normalizedChars == "\u{0e}" { return 1 }    // Ctrl+N
        if keyCode == 35 || normalizedChars == "p" || normalizedChars == "\u{10}" { return -1 }   // Ctrl+P
        if keyCode == 38 || normalizedChars == "j" || normalizedChars == "\u{0a}" { return 1 }    // Ctrl+J
        if keyCode == 40 || normalizedChars == "k" || normalizedChars == "\u{0b}" { return -1 }   // Ctrl+K
    }

    return nil
}

func shouldConsumeShortcutWhileCommandPaletteVisible(
    isCommandPaletteVisible: Bool,
    normalizedFlags: NSEvent.ModifierFlags,
    chars: String,
    keyCode: UInt16
) -> Bool {
    guard isCommandPaletteVisible else { return false }

    // Escape dismisses the palette, and must not leak through to the
    // underlying terminal or browser content.
    if normalizedFlags.isEmpty, keyCode == 53 {
        return true
    }

    guard normalizedFlags.contains(.command) else { return false }

    let normalizedChars = chars.lowercased()

    if normalizedFlags == [.command] {
        if normalizedChars == "a"
            || normalizedChars == "c"
            || normalizedChars == "v"
            || normalizedChars == "x"
            || normalizedChars == "z"
            || normalizedChars == "y" {
            return false
        }

        switch keyCode {
        case 51, 117, 123, 124:
            return false
        default:
            break
        }
    }

    if normalizedFlags == [.command, .shift], normalizedChars == "z" {
        return false
    }

    return true
}

func shouldSubmitCommandPaletteWithReturn(
    keyCode: UInt16,
    flags: NSEvent.ModifierFlags
) -> Bool {
    guard keyCode == 36 || keyCode == 76 else { return false }
    let normalizedFlags = flags
        .intersection(.deviceIndependentFlagsMask)
        .subtracting([.numericPad, .function, .capsLock])
    return normalizedFlags == [] || normalizedFlags == [.shift]
}

func commandPaletteFieldEditorHasMarkedText(in window: NSWindow) -> Bool {
    guard let editor = window.firstResponder as? NSTextView,
          editor.isFieldEditor else {
        return false
    }
    return editor.hasMarkedText()
}

func shouldHandleCommandPaletteShortcutEvent(
    _ event: NSEvent,
    paletteWindow: NSWindow?
) -> Bool {
    guard let paletteWindow else { return false }
    if let eventWindow = event.window {
        return eventWindow === paletteWindow
    }
    let eventWindowNumber = event.windowNumber
    if eventWindowNumber > 0 {
        return eventWindowNumber == paletteWindow.windowNumber
    }
    if let keyWindow = NSApp.keyWindow {
        return keyWindow === paletteWindow
    }
    return false
}

enum BrowserZoomShortcutAction: Equatable {
    case zoomIn
    case zoomOut
    case reset
}

struct CommandPaletteDebugResultRow {
    let commandId: String
    let title: String
    let shortcutHint: String?
    let trailingLabel: String?
    let score: Int
}

struct CommandPaletteDebugSnapshot {
    let query: String
    let mode: String
    let results: [CommandPaletteDebugResultRow]

    static let empty = CommandPaletteDebugSnapshot(query: "", mode: "commands", results: [])
}

func browserZoomShortcutAction(
    flags: NSEvent.ModifierFlags,
    chars: String,
    keyCode: UInt16,
    literalChars: String? = nil
) -> BrowserZoomShortcutAction? {
    let normalizedFlags = flags
        .intersection(.deviceIndependentFlagsMask)
        .subtracting([.numericPad, .function])
    let hasCommand = normalizedFlags.contains(.command)
    let hasOnlyCommandAndOptionalShift = hasCommand && normalizedFlags.isDisjoint(with: [.control, .option])

    guard hasOnlyCommandAndOptionalShift else { return nil }
    let keys = browserZoomShortcutKeyCandidates(
        chars: chars,
        literalChars: literalChars,
        keyCode: keyCode
    )

    if keys.contains("=") || keys.contains("+") || keyCode == 24 || keyCode == 69 { // kVK_ANSI_Equal / kVK_ANSI_KeypadPlus
        return .zoomIn
    }

    if keys.contains("-") || keys.contains("_") || keyCode == 27 || keyCode == 78 { // kVK_ANSI_Minus / kVK_ANSI_KeypadMinus
        return .zoomOut
    }

    if keys.contains("0") || keyCode == 29 || keyCode == 82 { // kVK_ANSI_0 / kVK_ANSI_Keypad0
        return .reset
    }

    return nil
}

func browserZoomShortcutKeyCandidates(
    chars: String,
    literalChars: String?,
    keyCode: UInt16
) -> Set<String> {
    var keys: Set<String> = [chars.lowercased()]

    if let literalChars, !literalChars.isEmpty {
        keys.insert(literalChars.lowercased())
    }

    if let layoutChar = KeyboardLayout.character(forKeyCode: keyCode), !layoutChar.isEmpty {
        keys.insert(layoutChar)
    }

    return keys
}

func shouldSuppressSplitShortcutForTransientTerminalFocusInputs(
    firstResponderIsWindow: Bool,
    hostedSize: CGSize,
    hostedHiddenInHierarchy: Bool,
    hostedAttachedToWindow: Bool
) -> Bool {
    guard firstResponderIsWindow else { return false }
    let tinyGeometry = hostedSize.width <= 1 || hostedSize.height <= 1
    return tinyGeometry || hostedHiddenInHierarchy || !hostedAttachedToWindow
}

func shouldRouteTerminalFontZoomShortcutToGhostty(
    firstResponderIsGhostty: Bool,
    flags: NSEvent.ModifierFlags,
    chars: String,
    keyCode: UInt16,
    literalChars: String? = nil
) -> Bool {
    guard firstResponderIsGhostty else { return false }
    return browserZoomShortcutAction(
        flags: flags,
        chars: chars,
        keyCode: keyCode,
        literalChars: literalChars
    ) != nil
}

@discardableResult
func startOrFocusTerminalSearch(
    _ terminalSurface: TerminalSurface,
    searchFocusNotifier: @escaping (TerminalSurface) -> Void = {
        NotificationCenter.default.post(name: .ghosttySearchFocus, object: $0)
    }
) -> Bool {
    if terminalSurface.searchState != nil {
        searchFocusNotifier(terminalSurface)
        return true
    }

    if terminalSurface.performBindingAction("start_search") {
        DispatchQueue.main.async { [weak terminalSurface] in
            guard let terminalSurface, terminalSurface.searchState == nil else { return }
            terminalSurface.searchState = TerminalSurface.SearchState()
            searchFocusNotifier(terminalSurface)
        }
        return true
    }

    terminalSurface.searchState = TerminalSurface.SearchState()
    searchFocusNotifier(terminalSurface)
    return true
}

/// Let AppKit own native Cmd+` window cycling so key-window changes do not
/// re-enter our direct-to-menu shortcut path.
func shouldRouteCommandEquivalentDirectlyToMainMenu(_ event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    guard flags.contains(.command) else { return false }

    let normalizedFlags = flags.subtracting([.numericPad, .function, .capsLock])
    if event.keyCode == 50,
       normalizedFlags == [.command] || normalizedFlags == [.command, .shift] {
        return false
    }

    return true
}

func cmuxOwningGhosttyView(for responder: NSResponder?) -> GhosttyNSView? {
    guard let responder else { return nil }
    if let ghosttyView = responder as? GhosttyNSView {
        return ghosttyView
    }

    if let view = responder as? NSView,
       let ghosttyView = cmuxOwningGhosttyView(for: view) {
        return ghosttyView
    }

    if let textView = responder as? NSTextView,
       let delegateView = textView.delegate as? NSView,
       let ghosttyView = cmuxOwningGhosttyView(for: delegateView) {
        return ghosttyView
    }

    var current = responder.nextResponder
    while let next = current {
        if let ghosttyView = next as? GhosttyNSView {
            return ghosttyView
        }
        if let view = next as? NSView,
           let ghosttyView = cmuxOwningGhosttyView(for: view) {
            return ghosttyView
        }
        current = next.nextResponder
    }

    return nil
}

private func cmuxOwningGhosttyView(for view: NSView) -> GhosttyNSView? {
    if let ghosttyView = view as? GhosttyNSView {
        return ghosttyView
    }

    var current: NSView? = view.superview
    while let candidate = current {
        if let ghosttyView = candidate as? GhosttyNSView {
            return ghosttyView
        }
        current = candidate.superview
    }

    return nil
}

#if DEBUG
func browserZoomShortcutTraceCandidate(
    flags: NSEvent.ModifierFlags,
    chars: String,
    keyCode: UInt16,
    literalChars: String? = nil
) -> Bool {
    let normalizedFlags = flags
        .intersection(.deviceIndependentFlagsMask)
        .subtracting([.numericPad, .function])
    guard normalizedFlags.contains(.command) else { return false }

    let keys = browserZoomShortcutKeyCandidates(
        chars: chars,
        literalChars: literalChars,
        keyCode: keyCode
    )
    if keys.contains("=") || keys.contains("+") || keys.contains("-") || keys.contains("_") || keys.contains("0") {
        return true
    }
    switch keyCode {
    case 24, 27, 29, 69, 78, 82: // ANSI and keypad zoom keys
        return true
    default:
        return false
    }
}

func browserZoomShortcutTraceFlagsString(_ flags: NSEvent.ModifierFlags) -> String {
    let normalizedFlags = flags
        .intersection(.deviceIndependentFlagsMask)
        .subtracting([.numericPad, .function])
    var parts: [String] = []
    if normalizedFlags.contains(.command) { parts.append("Cmd") }
    if normalizedFlags.contains(.shift) { parts.append("Shift") }
    if normalizedFlags.contains(.option) { parts.append("Opt") }
    if normalizedFlags.contains(.control) { parts.append("Ctrl") }
    return parts.isEmpty ? "none" : parts.joined(separator: "+")
}

func browserZoomShortcutTraceActionString(_ action: BrowserZoomShortcutAction?) -> String {
    guard let action else { return "none" }
    switch action {
    case .zoomIn: return "zoomIn"
    case .zoomOut: return "zoomOut"
    case .reset: return "reset"
    }
}
#endif

func shouldSuppressWindowMoveForFolderDrag(hitView: NSView?) -> Bool {
    var candidate = hitView
    while let view = candidate {
        if view is DraggableFolderNSView {
            return true
        }
        candidate = view.superview
    }
    return false
}

func shouldSuppressWindowMoveForFolderDrag(window: NSWindow, event: NSEvent) -> Bool {
    guard event.type == .leftMouseDown,
          window.isMovable,
          let contentView = window.contentView else {
        return false
    }

    let contentPoint = contentView.convert(event.locationInWindow, from: nil)
    let hitView = contentView.hitTest(contentPoint)
    return shouldSuppressWindowMoveForFolderDrag(hitView: hitView)
}

enum TerminationTelemetry {
    static func flushIfEnabled(isEnabled: Bool, flush: @escaping @Sendable () -> Void) {
        guard isEnabled else { return }
        // PostHog can synchronously wait on its worker, which can in turn need main.
        DispatchQueue.global(qos: .utility).async(execute: flush)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSMenuItemValidation {
    static var shared: AppDelegate?

    private static let cachedIsRunningUnderXCTest = detectRunningUnderXCTest(ProcessInfo.processInfo.environment)

    private var isRunningUnderXCTestCached: Bool {
        Self.cachedIsRunningUnderXCTest
    }

    private static func detectRunningUnderXCTest(_ env: [String: String]) -> Bool {
        if env["XCTestConfigurationFilePath"] != nil { return true }
        if env["XCTestBundlePath"] != nil { return true }
        if env["XCTestSessionIdentifier"] != nil { return true }
        if env["XCInjectBundle"] != nil { return true }
        if env["XCInjectBundleInto"] != nil { return true }
        if env["DYLD_INSERT_LIBRARIES"]?.contains("libXCTest") == true { return true }
        if env.keys.contains(where: { $0.hasPrefix("CMUX_UI_TEST_") }) { return true }
        return false
    }

    private func isRunningUnderXCTest(_ env: [String: String]) -> Bool {
        // On some macOS/Xcode setups, the app-under-test process doesn't get
        // `XCTestConfigurationFilePath`. Use a broader set of signals so UI tests
        // can reliably skip heavyweight startup work and bring up a window.
        Self.detectRunningUnderXCTest(env)
    }

    private final class MainWindowContext {
        let windowId: UUID
        let workspaceManager: WorkspaceManager
        let sidebarState: SidebarState
        let sidebarSelectionState: SidebarSelectionState
        weak var window: NSWindow?

        init(
            windowId: UUID,
            workspaceManager: WorkspaceManager,
            sidebarState: SidebarState,
            sidebarSelectionState: SidebarSelectionState,
            window: NSWindow?
        ) {
            self.windowId = windowId
            self.workspaceManager = workspaceManager
            self.sidebarState = sidebarState
            self.sidebarSelectionState = sidebarSelectionState
            self.window = window
        }
    }

    @MainActor
    private final class WeakWorkspaceManagerReference {
        weak var value: WorkspaceManager?

        init(_ value: WorkspaceManager) {
            self.value = value
        }
    }

    private final class MainWindowController: NSWindowController, NSWindowDelegate {
        var onClose: (() -> Void)?

        func windowWillClose(_ notification: Notification) {
            onClose?()
        }
    }

    /// Sits in front of a main window's own delegate (SwiftUI's, or a
    /// `MainWindowController`), answers `windowShouldClose` through the close
    /// prompt, and forwards everything else unchanged.
    fileprivate final class MainWindowCloseGuardDelegate: NSObject, NSWindowDelegate {
        private let forward: NSWindowDelegate?
        private weak var owner: AppDelegate?

        init(forwardingTo forward: NSWindowDelegate?, owner: AppDelegate) {
            self.forward = forward
            self.owner = owner
        }

        override func responds(to aSelector: Selector!) -> Bool {
            super.responds(to: aSelector) || (forward?.responds(to: aSelector) ?? false)
        }

        override func forwardingTarget(for aSelector: Selector!) -> Any? {
            if let forward, forward.responds(to: aSelector) { return forward }
            return super.forwardingTarget(for: aSelector)
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            guard owner?.mainWindowShouldClose(sender) ?? true else { return false }
            return forward?.windowShouldClose?(sender) ?? true
        }

        func windowWillClose(_ notification: Notification) {
            forward?.windowWillClose?(notification)
            // Must stay last: this drops the guard's only strong reference, so
            // `self` may be released as it returns.
            if let window = notification.object as? NSWindow {
                owner?.mainWindowCloseGuardDidClose(window)
            }
        }
    }

    struct ScriptableMainWindowState {
        let windowId: UUID
        let workspaceManager: WorkspaceManager
        let window: NSWindow?
    }

    struct SessionDisplayGeometry {
        let displayID: UInt32?
        let frame: CGRect
        let visibleFrame: CGRect
    }

    weak var workspaceManager: WorkspaceManager?
    weak var notificationStore: TerminalNotificationStore?
    weak var sidebarState: SidebarState?
    weak var fullscreenControlsViewModel: TitlebarControlsViewModel?
    weak var sidebarSelectionState: SidebarSelectionState?
    var shortcutLayoutCharacterProvider: (UInt16, NSEvent.ModifierFlags) -> String? = KeyboardLayout.character(forKeyCode:modifierFlags:)
    private var lifecycleSnapshotObservers: [NSObjectProtocol] = []
    private var windowKeyObserver: NSObjectProtocol?
    private var shortcutMonitor: Any?
    private var historyMouseButtonMonitor: Any?
    private var shortcutDefaultsObserver: NSObjectProtocol?
    private var menuBarVisibilityObserver: NSObjectProtocol?
    private var splitButtonTooltipRefreshScheduled = false
    private var ghosttyConfigObserver: NSObjectProtocol?
    private var appearanceObservation: NSKeyValueObservation?
    private var ghosttyGotoSplitLeftShortcut: StoredShortcut?
    private var ghosttyGotoSplitRightShortcut: StoredShortcut?
    private var ghosttyGotoSplitUpShortcut: StoredShortcut?
    private var ghosttyGotoSplitDownShortcut: StoredShortcut?
    private var browserAddressBarFocusedPanelId: UUID?
    private var browserOmnibarRepeatStartWorkItem: DispatchWorkItem?
    private var browserOmnibarRepeatTickWorkItem: DispatchWorkItem?
    private var browserOmnibarRepeatKeyCode: UInt16?
    private var browserOmnibarRepeatDelta: Int = 0
    private var browserAddressBarFocusObserver: NSObjectProtocol?
    private var browserAddressBarBlurObserver: NSObjectProtocol?
    // The delegate adaptor may initialize before c11App.init arbitrates a
    // duplicate launch. Defer updater preferences and Sparkle construction.
    private lazy var updateController = UpdateController()
    private lazy var titlebarAccessoryController = UpdateTitlebarAccessoryController(viewModel: updateViewModel)
    private let windowDecorationsController = WindowDecorationsController()
    private var menuBarExtraController: MenuBarExtraController?
    private static let serviceErrorNoPath = NSString(string: String(localized: "error.clipboardFolderPath", defaultValue: "Could not load any folder path from the clipboard."))
    private static let didInstallWindowKeyEquivalentSwizzle: Void = {
        let targetClass: AnyClass = NSWindow.self
        let originalSelector = #selector(NSWindow.performKeyEquivalent(with:))
        let swizzledSelector = #selector(NSWindow.cmux_performKeyEquivalent(with:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()
    private static let didInstallWindowFirstResponderSwizzle: Void = {
        let targetClass: AnyClass = NSWindow.self
        let originalSelector = #selector(NSWindow.makeFirstResponder(_:))
        let swizzledSelector = #selector(NSWindow.cmux_makeFirstResponder(_:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()
    private static let didInstallWindowSendEventSwizzle: Void = {
        let targetClass: AnyClass = NSWindow.self
        let originalSelector = #selector(NSWindow.sendEvent(_:))
        let swizzledSelector = #selector(NSWindow.cmux_sendEvent(_:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()
    private static let didInstallApplicationSendEventSwizzle: Void = {
        let targetClass: AnyClass = NSApplication.self
        let originalSelector = #selector(NSApplication.sendEvent(_:))
        let swizzledSelector = #selector(NSApplication.cmux_applicationSendEvent(_:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()

#if DEBUG
    private var didSetupJumpUnreadUITest = false
    private var jumpUnreadFocusExpectation: (workspaceId: UUID, surfaceId: UUID)?
    private var jumpUnreadFocusObserver: NSObjectProtocol?
    private var didSetupGotoSplitUITest = false
    private var didSetupBonsplitTabDragUITest = false
    private var bonsplitTabDragUITestRecorder: DispatchSourceTimer?
    private var gotoSplitUITestObservers: [NSObjectProtocol] = []
    private var didSetupMultiWindowNotificationsUITest = false
    private var didSetupDisplayResolutionUITestDiagnostics = false
    private var displayResolutionUITestObservers: [NSObjectProtocol] = []
    private struct UITestRenderDiagnosticsSnapshot {
        let panelId: UUID
        let drawCount: Int
        let presentCount: Int
        let lastPresentTime: Double
        let windowVisible: Bool
        let appIsActive: Bool
        let desiredFocus: Bool
        let isFirstResponder: Bool
    }
    var debugCloseMainWindowConfirmationHandler: ((NSWindow) -> Bool)?
    /// Tests capture the New Agent shortcut's resolved workspace, pane and
    /// window here instead of spawning a real agent process.
    var debugNewAgentLaunchHandler: ((Workspace, PaneID, NSWindow?) -> Void)?
    // Keep debug-only windows alive when tests intentionally inject key mismatches.
    private var debugDetachedContextWindows: [NSWindow] = []

    private func childExitKeyboardProbePath() -> String? {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_CHILD_EXIT_KEYBOARD_SETUP"] == "1",
              let path = env["CMUX_UI_TEST_CHILD_EXIT_KEYBOARD_PATH"],
              !path.isEmpty else {
            return nil
        }
        return path
    }

    private func childExitKeyboardProbeHex(_ value: String?) -> String {
        guard let value else { return "" }
        return value.unicodeScalars
            .map { String(format: "%04X", $0.value) }
            .joined(separator: ",")
    }

    private func writeChildExitKeyboardProbe(_ updates: [String: String], increments: [String: Int] = [:]) {
        guard let path = childExitKeyboardProbePath() else { return }
        var payload: [String: String] = {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
                return [:]
            }
            return object
        }()
        for (key, by) in increments {
            let current = Int(payload[key] ?? "") ?? 0
            payload[key] = String(current + by)
        }
        for (key, value) in updates {
            payload[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
#endif

    private var mainWindowContexts: [ObjectIdentifier: MainWindowContext] = [:]
    /// Weak index lets resume checks see a retained surface after its window
    /// context unregisters, without extending the manager's lifetime.
    private var knownWorkspaceManagers: [ObjectIdentifier: WeakWorkspaceManagerReference] = [:]
    private var mainWindowControllers: [MainWindowController] = []
    private var startupSessionSnapshot: AppSessionSnapshot?
    private var didPrepareStartupSessionSnapshot = false
    /// C11-24 review (B2): captured at launch and consumed in
    /// `prepareStartupSessionSnapshotIfNeeded` *after* `seedFromSnapshot`
    /// runs, so crash recovery can never race ahead of the bridge seed and
    /// let stale .alive/.suspended refs through.
    private var priorShutdownAtLaunch: ShutdownSentinel.PriorShutdown = .missing
    /// C11-131: guards the read-prior-then-write-dirty arming so it runs
    /// exactly once, at whichever of `applicationDidFinishLaunching` or
    /// `prepareStartupSessionSnapshotIfNeeded` fires first. The two race
    /// under the SwiftUI lifecycle (configure → prepare is driven from the
    /// view tree, not the app-delegate callback), and a direct binary launch
    /// can invert the order so prepare wins. Reading the sentinel before
    /// `writeDirty` is load-bearing — afterward this run's own dirty marker
    /// would masquerade as the prior shutdown — so the capture must be armed
    /// from whichever path runs first.
    private var didArmShutdownSentinel = false
    private var resolvedResumeRecoveryMode: ResumeRecoveryMode?
    /// How long launch blocked main waiting for the conversation seed (C11-468).
    private(set) var startupConversationSeedWaitMs = 0
    private var didEmitResolvedResumeRecoveryMode = false
    /// C11-568: this run's launch stamp, also written into the dirty
    /// sentinel, so the next launch can tell this run's relaunch record from
    /// an older one.
    private var relaunchRunLaunchedAt = Date()
    /// C11-568: the previous run's record, consumed at arming.
    private var priorRelaunchRecord: RelaunchRecord?
    private var relaunchNoticeLedger = RelaunchNotice.Ledger()
    private var didEmitRelaunchedEvent = false
    /// Refs at the last autosave copy; any change means a new copy.
    private var lastPersistedRelaunchRefs: [String: [RelaunchRecord.RefEntry]]?
    /// Serializes relaunch record writes off main. Notice delivery has its
    /// own queue so quit never waits behind inbox scans.
    private let relaunchQueue = DispatchQueue(label: "c11.relaunch.record", qos: .utility)
    private let relaunchNoticeQueue = DispatchQueue(label: "c11.relaunch.notice", qos: .utility)
    private var didAttemptStartupSessionRestore = false
    private(set) var didCompleteInitialSessionRestore = false
    private var hcRecoveredTerminals: HCRecoveredTerminalController?
    private var deferredStartupSessionRestore: ((NSWindow) -> Void)?
    private(set) var isApplyingStartupSessionRestore = false
    private var didApplyStartupPanelLineageSnapshot = false
    private var launchResumeDecision: LaunchResumeDecision?
    private var sessionAutosaveTimer: DispatchSourceTimer?
    private var sessionAutosaveTickInFlight = false
    private var sessionAutosaveDeferredRetryPending = false
    /// C11H-101: set by the debounced layout save so the next tick writes even
    /// when the fingerprint is unchanged (a rename changes no count the
    /// fingerprint hashes). Cleared when that tick passes its fingerprint check.
    private var sessionAutosaveForcePending = false
    /// C11H-101: coalesces create/close/move/rename into one save ~2 s later.
    private lazy var layoutSaveDebouncer = SessionSaveDebouncer(fire: { [weak self] sources in
        self?.runDebouncedLayoutSave(sources: sources)
    })
    private let sessionPersistenceQueue = DispatchQueue(
        label: "com.stage11.c11.sessionPersistence",
        qos: .utility
    )
#if DEBUG
    // Lets the lifecycle regression observe the real resign callback's writer boundary.
    var resignSnapshotWriterOverrideForTesting: (() -> Void)?
#endif
    private nonisolated static let launchServicesRegistrationQueue = DispatchQueue(
        label: "com.stage11.c11.launchServicesRegistration",
        qos: .utility
    )
    private nonisolated static func enqueueLaunchServicesRegistrationWork(_ work: @escaping @Sendable () -> Void) {
        launchServicesRegistrationQueue.async(execute: work)
    }
    private var lastSessionAutosaveFingerprint: Int?
    private var lastSessionAutosavePersistedAt: Date = .distantPast
    private var lastTypingActivityAt: TimeInterval = 0
    private var lastBackgroundedAt: Date?
    private var didHandleExplicitOpenIntentAtStartup = false
    private(set) var isTerminatingApp = false
    /// C11H-100: TERM quits cleanly once the startup restore is ready.
    private let terminationSignalQuit = TerminationSignalQuit()
    private var didPersistCleanShutdownSnapshot = false
    /// The snapshot on disk was written, conversations suspended, as the last
    /// main window closed; cleared when a window registers again.
    private var didPersistLastWindowSnapshot = false
    private var didInstallLifecycleSnapshotObservers = false
    private var didDisableSuddenTermination = false
    private var commandPaletteVisibilityByWindowId: [UUID: Bool] = [:]
    private var commandPalettePendingOpenByWindowId: [UUID: Bool] = [:]
    private var commandPaletteRecentRequestAtByWindowId: [UUID: TimeInterval] = [:]
    private var commandPaletteEscapeSuppressionByWindowId: Set<UUID> = []
    private var commandPaletteEscapeSuppressionStartedAtByWindowId: [UUID: TimeInterval] = [:]
    private var commandPaletteSelectionByWindowId: [UUID: Int] = [:]
    private var commandPaletteSnapshotByWindowId: [UUID: CommandPaletteDebugSnapshot] = [:]
    private static let commandPaletteRequestGraceInterval: TimeInterval = 1.25
    private static let commandPalettePendingOpenMaxAge: TimeInterval = 8.0
    private static let sessionAutosaveTypingQuietPeriod: TimeInterval = 0.65

    var updateViewModel: UpdateViewModel {
        updateController.viewModel
    }

#if DEBUG
    private func pointerString(_ object: AnyObject?) -> String {
        guard let object else { return "nil" }
        return String(describing: Unmanaged.passUnretained(object).toOpaque())
    }

    private func summarizeContextForWorkspaceRouting(_ context: MainWindowContext?) -> String {
        guard let context else { return "nil" }
        let window = context.window ?? windowForMainWindowId(context.windowId)
        let windowNumber = window?.windowNumber ?? -1
        let key = window?.isKeyWindow == true ? 1 : 0
        let main = window?.isMainWindow == true ? 1 : 0
        let visible = window?.isVisible == true ? 1 : 0
        let selected = context.workspaceManager.selectedWorkspaceId.map { String($0.uuidString.prefix(8)) } ?? "nil"
        return "wid=\(context.windowId.uuidString.prefix(8)) win=\(windowNumber) key=\(key) main=\(main) vis=\(visible) tabs=\(context.workspaceManager.workspaces.count) sel=\(selected) tm=\(pointerString(context.workspaceManager))"
    }

    private func summarizeAllContextsForWorkspaceRouting() -> String {
        guard !mainWindowContexts.isEmpty else { return "<none>" }
        return mainWindowContexts.values
            .map { summarizeContextForWorkspaceRouting($0) }
            .joined(separator: " | ")
    }

    private func logWorkspaceCreationRouting(
        phase: String,
        source: String,
        reason: String,
        event: NSEvent?,
        chosenContext: MainWindowContext?,
        workspaceId: UUID? = nil,
        workingDirectory: String? = nil
    ) {
        let eventWindowNumber = event?.window?.windowNumber ?? -1
        let eventNumber = event?.windowNumber ?? -1
        let eventChars = event?.charactersIgnoringModifiers ?? ""
        let eventKeyCode = event.map { String($0.keyCode) } ?? "nil"
        let keyWindowNumber = NSApp.keyWindow?.windowNumber ?? -1
        let mainWindowNumber = NSApp.mainWindow?.windowNumber ?? -1
        let ws = workspaceId.map { String($0.uuidString.prefix(8)) } ?? "nil"
        let wd = workingDirectory.map { String($0.prefix(120)) } ?? "-"
        FocusLogStore.shared.append(
            "cmdn.route phase=\(phase) src=\(source) reason=\(reason) eventWin=\(eventWindowNumber) eventNum=\(eventNumber) keyCode=\(eventKeyCode) chars=\(eventChars) keyWin=\(keyWindowNumber) mainWin=\(mainWindowNumber) activeTM=\(pointerString(workspaceManager)) chosen={\(summarizeContextForWorkspaceRouting(chosenContext))} ws=\(ws) wd=\(wd) contexts=[\(summarizeAllContextsForWorkspaceRouting())]"
        )
    }
#endif

    override init() {
        super.init()
        Self.shared = self
        PanelAttentionService.shared.installCloseObserver()
        PanelLineage.shared.installConversationStoreCloseObserver()
        PanelAllocationRegistry.installCloseObserver()
        HCShardPlacement.installCloseObserver()
        HCPanelRestoreState.installCloseObserver()
    }

    private lazy var externalPanelLinks = ExternalPanelLinkPresenter(
        resolve: { [weak self] in self?.externalPanelLinkDestination($0) },
        open: { [weak self] in self?.openPanelLink($0, cause: "external_link") == true }
    )

    private var externalPanelLinkStartupHold = ExternalPanelLinkStartupHold()

    private func receiveExternalPanelLink(_ href: String) {
        if !didCompleteInitialSessionRestore {
            if let held = externalPanelLinkStartupHold.capture(href, now: ProcessInfo.processInfo.systemUptime) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                    self?.externalPanelLinkStartupHold.expire(id: held.id, now: ProcessInfo.processInfo.systemUptime)
                }
            }
            return
        }
        externalPanelLinks.receive(href)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // The SwiftUI delegate continues scene creation after forwarding its
        // open-URL callback to this adaptor. Consume c11 at the Apple Event
        // boundary instead, before that window-creation fallback can run.
        NSAppleEventManager.shared().setEventHandler(self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }

    @objc private func handleGetURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        Self.routeExternalGetURL(event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
            panelLink: { href in
                let started = ProcessInfo.processInfo.systemUptime
                PanelLinkActivation.log(target: "", origin: "external", activation: "open_batch",
                    result: "event=4755524c/4755524c,urls=1,c11=1,files=0")
                receiveExternalPanelLink(href)
                PanelLinkActivation.log(target: "", origin: "external", activation: "open_batch_end",
                    result: "elapsed_us=\(Int((ProcessInfo.processInfo.systemUptime - started) * 1_000_000))")
            }, otherURL: { url in
                // Preserve the existing SwiftUI/AppKit delegate route for web
                // and other URLs. Only c11 bypasses it. odoc and Dock reopen
                // keep their original Apple Event handlers entirely.
                NSApp.delegate?.application?(NSApp, open: [url])
            })
    }

    /// A bounded prefix recognizes c11 before URL parsing, including malformed
    /// payloads. Never forward a c11 spelling into SwiftUI scene creation.
    static func routeExternalGetURL(_ href: String?, panelLink: (String) -> Void, otherURL: (URL) -> Void) {
        guard let href else { return }
        let prefix = String(decoding: href.utf8.prefix(129), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard prefix.contains(":") else { return }
        if PanelLinkFormat.acceptedScheme(prefixOf: prefix) != nil {
            panelLink(href)
            return
        }
        guard let url = URL(string: href) else { return }
        if PanelLinkTarget.usesScheme(url) {
            panelLink(href)
        } else {
            otherURL(url)
        }
    }

    /// Event classification is exclusive even when a c11 request is malformed,
    /// pending, or rate-limited. A mixed event never reaches folder opening.
    static func routeExternalOpenURLs(_ urls: [URL], panelLink: (URL) -> Void, directories: ([URL]) -> Void) {
        if let link = urls.first(where: PanelLinkTarget.usesScheme) {
            panelLink(link)
            return
        }
        directories(urls)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let receivedAt = ProcessInfo.processInfo.systemUptime
        defer {
            let elapsed = (ProcessInfo.processInfo.systemUptime - receivedAt) * 1_000_000
            PanelLinkActivation.log(target: "", origin: "external", activation: "open_batch_end",
                result: "elapsed_us=\(Int(elapsed))")
        }
        // Record event boundaries without logging untrusted URL text. Launch
        // Services may split one sender's URL list into distinct Apple Events.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let eventClass = String(format: "%08x", event?.eventClass ?? 0)
        let eventID = String(format: "%08x", event?.eventID ?? 0)
        let panelLinks = urls.filter(PanelLinkTarget.usesScheme).count
        let files = urls.filter(\.isFileURL).count
        PanelLinkActivation.log(target: "", origin: "external", activation: "open_batch",
            result: "event=\(eventClass)/\(eventID),urls=\(urls.count),c11=\(panelLinks),files=\(files)")
        Self.routeExternalOpenURLs(urls, panelLink: { receiveExternalPanelLink($0.absoluteString) }, directories: { urls in
            let directories = externalOpenDirectories(from: urls)
            guard !directories.isEmpty else { return }
            prepareForExplicitOpenIntentAtStartup()
            for directory in directories {
                openWorkspaceForExternalDirectory(
                    workingDirectory: directory,
                    debugSource: "application.openURLs"
                )
            }
        })
    }

    private func migrateLegacyPreferencesIfNeeded() {
        // c11 does not read ai.manaflow.cmuxterm, com.cmuxterm.app, or
        // com.stage11.c11. Ticket 10 owns the installer's one-time import.
        _ = Self.importedLegacyPreferenceCount { _ in nil }
    }

    /// Test seam. The count is always zero: no legacy domain is opened.
    nonisolated static func importedLegacyPreferenceCount(
        readDomain: (String) -> [String: Any]?
    ) -> Int {
        _ = readDomain
        return 0
    }

    /// Decide whether to skip the one-shot legacy-prefs migration. Pure
    /// function for testability — no UserDefaults or Bundle access. Marked
    /// `nonisolated` so unit tests can call it off the main actor.
    ///
    /// Skip when:
    ///   - the bundle id is a debug variant (`com.stage11.c11.debug` and any
    ///     future `.debug.<suffix>` tagged form). Debug builds want clean
    ///     profiles for repeatable first-run UX testing (welcome workspace,
    ///     TCC primer, agent-skills onboarding) instead of inheriting state
    ///     from a pre-existing `com.cmuxterm.app` install on the same machine.
    ///   - `CMUX_DISABLE_LEGACY_MIGRATION=1` is set. Escape hatch for forcing
    ///     skip on a release bundle (e.g. a release build run from a CI
    ///     fixture or a maintainer's clean-install validation). Any other
    ///     value (including `0`, empty, unset) does NOT force-enable.
    nonisolated static func legacyMigrationShouldSkip(
        bundleId: String,
        env: [String: String]
    ) -> Bool {
        // Every bundle skips. The copy itself is gone; this remains so older
        // call sites keep compiling and tests can see that a release id does
        // not opt in.
        _ = bundleId
        _ = env
        return true
    }

    /// C11-131: read the prior-shutdown sentinel (capturing the crash/clean
    /// decision) and then write this run's dirty marker. Idempotent: the
    /// read MUST precede the write, and must happen exactly once, before
    /// either `applicationDidFinishLaunching` or
    /// `prepareStartupSessionSnapshotIfNeeded` consumes `priorShutdownAtLaunch`.
    /// Called from both; whichever runs first arms it.
    private func armShutdownSentinelIfNeeded() {
        guard !didArmShutdownSentinel else { return }
        didArmShutdownSentinel = true
        let bundleId = Bundle.main.bundleIdentifier ?? C11Identity.releaseBundleIdentifier
        let priorShutdown = ShutdownSentinel.readPriorShutdown(bundleId: bundleId)
        priorShutdownAtLaunch = priorShutdown
#if DEBUG
        // dlog only exists in DEBUG (bonsplit DebugEventLog); the sentinel
        // logic stays live in Release — only the logging is gated.
        switch priorShutdown {
        case .clean(let at):
            dlog("shutdown.sentinel prior=clean at=\(at.timeIntervalSince1970)")
        case .dirty(let at):
            dlog("shutdown.sentinel prior=dirty launchedAt=\(at.map { String($0.timeIntervalSince1970) } ?? "nil") — crash recovery (deferred to post-seed)")
        case .missing:
            dlog("shutdown.sentinel prior=missing — first launch or sentinel unwritable")
        case .unreadable:
            dlog("shutdown.sentinel prior=unreadable — fail-closed dirty recovery")
        case .invalid:
            dlog("shutdown.sentinel prior=invalid — fail-closed dirty recovery")
        }
#endif
        // C11-568: consume the previous run's relaunch record before this
        // run can write its own, then stamp this run's dirty marker with the
        // launch time the record will carry.
        let launchedAt = Date()
        relaunchRunLaunchedAt = launchedAt
        if let recordURL = RelaunchRecordStore.url(bundleId: bundleId) {
            priorRelaunchRecord = RelaunchRecordStore.consume(url: recordURL, priorShutdown: priorShutdown)
        }
        ShutdownSentinel.writeDirty(bundleId: bundleId, at: launchedAt)
    }

    private func recordResolvedResumeRecoveryMode(_ mode: ResumeRecoveryMode) {
        resolvedResumeRecoveryMode = mode
        emitRelaunchedEventIfNeeded()
        guard !didEmitResolvedResumeRecoveryMode else { return }
        didEmitResolvedResumeRecoveryMode =
            EventEmitter.shared.emitConversationResumeMode(mode)
    }

    // MARK: - C11-568: relaunch record, notice and event

    /// One `app.relaunched` event per launch that followed an earlier run,
    /// with that run's short refs. Retried with the resume-mode event until
    /// the event log has started.
    private func emitRelaunchedEventIfNeeded() {
        guard !didEmitRelaunchedEvent else { return }
        let prior = priorShutdownAtLaunch
        if case .missing = prior, priorRelaunchRecord == nil {
            didEmitRelaunchedEvent = true
            return
        }
        didEmitRelaunchedEvent = EventEmitter.shared.emitRelaunched(
            priorShutdown: prior,
            restartedAt: relaunchRunLaunchedAt,
            record: priorRelaunchRecord
        )
    }

    /// C11H-238 graph churn meter: every live workspace and manager.
    func liveWorkspacesForDiagnostics() -> [Workspace] { relaunchLiveWorkspaces() }

    func updateViewModelForDiagnostics() -> UpdateViewModel? { updateViewModel }

    func sidebarStatesForDiagnostics() -> [(SidebarState, SidebarSelectionState)] {
        mainWindowContexts.values.map { ($0.sidebarState, $0.sidebarSelectionState) }
    }

    func liveWorkspaceManagersForDiagnostics() -> [WorkspaceManager] {
        var seen: Set<ObjectIdentifier> = []
        return (knownWorkspaceManagers.values.compactMap(\.value)
            + mainWindowContexts.values.map(\.workspaceManager)
            + [workspaceManager].compactMap { $0 })
            .filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// Every workspace of every live manager, once each.
    private func relaunchLiveWorkspaces() -> [Workspace] {
        var seenManagers: Set<ObjectIdentifier> = []
        var seenWorkspaces: Set<UUID> = []
        let managers = knownWorkspaceManagers.values.compactMap(\.value)
            + mainWindowContexts.values.map(\.workspaceManager)
            + [workspaceManager].compactMap { $0 }
        var out: [Workspace] = []
        for manager in managers where seenManagers.insert(ObjectIdentifier(manager)).inserted {
            for workspace in manager.workspaces where seenWorkspaces.insert(workspace.id).inserted {
                out.append(workspace)
            }
        }
        return out
    }

    /// Quit: measure each agent's background process groups (off main,
    /// bounded by `RelaunchProcessCount.quitTimeout`) and write the record
    /// with this run's refs. Runs before anything tears terminals down.
    private func writeRelaunchRecordForQuit() {
        guard let url = RelaunchRecordStore.url(
            bundleId: Bundle.main.bundleIdentifier ?? "com.stage11.c11"
        ) else { return }
        let agents = relaunchLiveWorkspaces().flatMap { $0.relaunchAgentProcesses() }
        let counts = RelaunchProcessCount.measure(agents: agents)
        var record = RelaunchRecord(
            runLaunchedAt: relaunchRunLaunchedAt.timeIntervalSince1970,
            writtenAt: Date().timeIntervalSince1970,
            reason: .quit,
            refs: TerminalController.shared.relaunchRefSnapshot()
        )
        if let counts {
            record.backgroundProcesses = Dictionary(
                uniqueKeysWithValues: counts.map { ($0.key.uuidString, $0.value.backgroundGroups) }
            )
            record.descendantProcesses = Dictionary(
                uniqueKeysWithValues: counts.map { ($0.key.uuidString, $0.value.descendants) }
            )
        }
        // Behind any autosave copy still queued, so the quit record lands last.
        relaunchQueue.sync {
            _ = RelaunchRecordStore.write(record, to: url)
        }
    }

    /// Autosave: keep a refs-only copy current, so a crash still leaves the
    /// next launch the old refs. Written only when a new ref was minted.
    private func persistRelaunchRefsIfChanged() {
        let refs = TerminalController.shared.relaunchRefSnapshot()
        guard refs != lastPersistedRelaunchRefs,
              let url = RelaunchRecordStore.url(
                  bundleId: Bundle.main.bundleIdentifier ?? "com.stage11.c11"
              ) else { return }
        lastPersistedRelaunchRefs = refs
        let record = RelaunchRecord(
            runLaunchedAt: relaunchRunLaunchedAt.timeIntervalSince1970,
            writtenAt: Date().timeIntervalSince1970,
            reason: .autosave,
            refs: refs
        )
        relaunchQueue.async {
            _ = RelaunchRecordStore.write(record, to: url)
        }
    }

    /// Called when this launch types a resume into `panelId`: one mailbox
    /// notice, at most once per panel per launch, delivered off main.
    func sendRelaunchNoticeIfNeeded(workspaceId: UUID, panelId: UUID) {
        // Only a launch that followed an earlier run restarted anything.
        if case .missing = priorShutdownAtLaunch, priorRelaunchRecord == nil { return }
        guard relaunchNoticeLedger.claim(panelId) else { return }
        let count = priorRelaunchRecord?.backgroundProcessCount(panelId: panelId)
        let restartedAt = relaunchRunLaunchedAt
        relaunchNoticeQueue.async {
            do {
                let stateURL = try MailboxLayout.defaultStateURL()
                _ = try RelaunchNotice.deliver(
                    workspaceId: workspaceId,
                    panelId: panelId,
                    restartedAt: restartedAt,
                    backgroundProcesses: count,
                    stateURL: stateURL
                )
            } catch {
                NSLog("c11.relaunch.notice_failed panel=%@ error=%@", panelId.uuidString, String(describing: error))
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        mirrorC11CmuxEnv()
        // C11H-207: a panel's tab released outside every c11 window opens in
        // a new window there.
        BonsplitController.onAnyTabDragStarted = { tabId in
            let bonsplitTabId = tabId.uuid
            DragTearOffWatcher.shared.begin("panel") { point in
                _ = AppDelegate.shared?.tearOffPanelToNewWindow(bonsplitTabId: bonsplitTabId, at: point)
            }
        }
        // C11H-127: no tip shows before this launch decides on the What's
        // different sheet (cleared once the sheet is up or known not to show).
        installTipBlocker()

        // Normally started before WorkspaceManager construction in cmuxApp.
        // Keep this idempotent fallback for alternate application hosts.
        EventEmitter.shared.start()
        // c11 (C11H-197): display.changed and window.moved events.
        WindowGeometryEventMonitor.shared.start()
        // C11-257 D: keep the local, self-contained messages page current.
        // The writer listens for message events from now on and rebuilds
        // off-main, reading the event and mailbox history, the first time
        // someone looks (C11H-439). XCTest hosts intentionally do not write
        // the operator's shared page.
        if !MessagesPageWriter.isRunningUnderXCTest() {
            MessagesPageWriter.shared.start()
        }
        if let resolvedResumeRecoveryMode {
            recordResolvedResumeRecoveryMode(resolvedResumeRecoveryMode)
        }

        // C11-24/C11-131: capture the prior-shutdown decision and arm this
        // run's dirty sentinel as early as possible — before any potential
        // crash path. The write must precede crashes; the read must precede
        // the write. Idempotent so a SwiftUI-driven `prepare` that already
        // ran does not double-write. Bundle-scoped so debug, release, and
        // concurrent c11 instances don't cross-contaminate.
        armShutdownSentinelIfNeeded()

        // C11-24 review (M3): kill-switch breadcrumb. The store
        // short-circuits four code paths silently when CMUX_DISABLE_-
        // CONVERSATION_STORE=1 is set; without a startup signal,
        // operators on the legacy fallback path don't notice until
        // something visibly regresses. Emit once at launch and surface
        // via `c11 conversation list --json` for diagnostics. (DEBUG-only:
        // dlog does not exist in Release builds.)
#if DEBUG
        if ConversationStorePolicy.isDisabled {
            dlog("conversation.kill_switch.engaged env=CMUX_DISABLE_CONVERSATION_STORE — falling back to AgentRestartRegistry")
        }
#endif

        // Crash visibility (separate rail from ShutdownSentinel above): if a
        // previous launch ended without applicationWillTerminate (Force Quit,
        // SIGKILL, jetsam, in-process crash Sentry didn't flush), archive that
        // marker as unclean-exit-<ts>.json. Survives signal-bypass termination
        // regardless of telemetry consent.
        LaunchSentinel.recordLaunchAndArchivePrevious()

        // Migrate preferences from legacy upstream cmux bundle IDs before anything
        // else touches UserDefaults. One-time, idempotent, guarded by a flag key.
        migrateLegacyPreferencesIfNeeded()

        // Existing users who've already seen the welcome are presumed to have
        // navigated macOS TCC dialogs the old way — don't surprise them with a
        // retroactive primer. Runs once, idempotent.
        TCCPrimer.migrateExistingUserIfNeeded()

        // C11H-319: an inherited "Custom File..." turn-end sound becomes an
        // imported file in c11's sound store. Imports off main; one-time.
        NotificationSoundLegacyMigration.run()

        // C11-203 Part D: build the model catalog index off-main so the first
        // agent-config editor open finds it ready. Parsing the compiled
        // snapshot is ~13 ms in Release and ~30 ms in Debug; cheap, but not on
        // a UI path. No subprocesses here — live re-enumeration is a separate,
        // explicitly-triggered refresh.
        ModelCatalogStore.warm()

        // C11-25: begin per-surface CPU/RSS sampling. Background timer; the
        // sidebar reads samples via `SurfaceMetricsSampler.shared.sample(...)`
        // during body eval. Idempotent — safe across UI tests that
        // re-init the app delegate.
        PanelMetricsSampler.shared.start()

        // Start watching the user themes directory for hot-reload.
        ThemeManager.shared.startWatchingUserThemes()

        let env = ProcessInfo.processInfo.environment
        let isRunningUnderXCTest = isRunningUnderXCTest(env)
        // C11-575: telemetry starts only in the production and nightly
        // identities with the user's consent, and never under XCTest.
        let telemetryStartup = TelemetryStartup(
            decision: TelemetrySettings.launchDecision,
            isRunningUnderXCTest: isRunningUnderXCTest
        )
        telemetryStartup.logIfOff { NSLog("%@", $0) }
        AppPresentationPolicy.apply(isRunningUnderXCTest: isRunningUnderXCTest)

        // C11H-364 L15-L18: a store folder an earlier c11 left 0755 closes at
        // launch, not at c11's next write there. Modes only, off main. XCTest
        // hosts leave the runner's home alone.
        if !isRunningUnderXCTest {
            DispatchQueue.global(qos: .utility).async {
                let home = FileManager.default.homeDirectoryForCurrentUser
                let changed = PrivateFileWriter.tightenExistingStoreRoots(PrivateFileWriter.storeRoots(home: home))
                if !changed.isEmpty {
                    NSLog("c11: private store folders set to 0700: %@", changed.map(\.lastPathComponent).joined(separator: " "))
                }
            }
        }

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleThemesReloadNotification(_:)),
            name: CmuxThemeNotifications.reloadConfig,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

        // Invalidate the GhosttyConfig cache when the system appearance changes so
        // light:X,dark:Y paired themes resolve to the correct variant on next load.
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            guard self != nil else { return }
            GhosttyConfig.invalidateLoadCache()
            DispatchQueue.main.async {
                GhosttyApp.shared.reloadConfiguration(source: "appearance.change")
            }
        }

#if DEBUG
        // UI tests run on a shared VM user profile, so persisted shortcuts can drift and make
        // key-equivalent routing flaky. Force defaults for deterministic tests.
        if isRunningUnderXCTest {
            KeyboardShortcutSettings.resetAll()
        }
#endif

#if DEBUG
        writeUITestDiagnosticsIfNeeded(stage: "didFinishLaunching")
        CmuxMainRunLoopStallMonitor.shared.installIfNeeded()
        CmuxMainThreadTurnProfiler.shared.installIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.writeUITestDiagnosticsIfNeeded(stage: "after1s")
        }
#endif

        // XCTest hosts are excluded: a test-harness assertion failure arrives as a
        // `fatal` event, which the outbound budget deliberately never throttles, so
        // it reads as a production crash and spends quota shared with every other
        // Stage 11 project. `Index out of range` in `ContiguousArrayBuffer` — 24
        // events across 5 "users" — was entirely `c11Tests` under XCTestCore.
        // PostHog and MainThreadHangMonitor already opt out the same way.
        telemetryStartup.startSentryIfAllowed { channel in
            // Pre-warm locale before Sentry to avoid a startup data race.
            // Locale initialization (os.locale.ensureLocale / NSLocale._preferredLanguages)
            // on the main thread can race with Sentry's background init thread
            // calling posix.getenv, causing a SIGSEGV ~134ms after launch.
            // Forcing locale access here before SentrySDK.start eliminates the race.
            // Related to: #836
            _ = Locale.current
            _ = NSLocale.preferredLanguages

            SentrySDK.start { options in
                options.dsn = "https://c89589d4b8d541c559b2d2933bb17cf2@o4511028450295808.ingest.us.sentry.io/4511304571158528"
                #if DEBUG
                options.environment = "development"
                options.debug = true
                #else
                options.environment = channel.sentryEnvironment
                options.debug = false
                #endif
                options.sendDefaultPii = false

                // Performance tracing (10% of transactions)
                options.tracesSampleRate = 0.1
                // Keep app-hang tracking enabled, but avoid reporting short main-thread stalls
                // as hangs in normal user interaction flows.
                options.appHangTimeoutInterval = 8.0
                // Attach stack traces to all events
                options.attachStacktrace = true
                // Avoid recursively capturing failed requests from Sentry's own ingestion endpoint.
                options.enableCaptureFailedRequests = false
                // Client-side ceiling on outbound events. The org's error quota is
                // shared across every Stage 11 project and this plan has no
                // server-side per-key rate limits, so one wedged install looping on
                // a single issue can exhaust the quota and blind everything else.
                // Crashes (fatal) are never throttled.
                options.beforeSend = { event in
                    let kind = SentryEventBudget.Kind.classify(
                        isFatal: event.level == .fatal,
                        categoryTag: event.tags?["category"]
                    )
                    guard SentryEventBudgetGate.shared.allow(kind) else { return nil }
                    return event
                }
            }
        }

        // Subscribe to MetricKit unconditionally: payloads stay local on disk
        // (~/Library/Logs/c11/metrickit/). Forwarding to Sentry is gated on
        // telemetry consent inside CrashDiagnostics itself.
        CrashDiagnostics.shared.install()

        // Real-time main-thread watchdog: captures a backtrace *while* main is
        // wedged (the beachball case a CFRunLoopObserver can't see). Writes a
        // local hang log unconditionally; forwards to Sentry/PostHog only with
        // telemetry consent. Opt out with C11_HANG_MONITOR=0.
        MainThreadHangMonitor.shared.installIfNeeded()
        GraphChurnMeter.startIfEnabled()
        WindowVisibilityGate.shared.install()

        telemetryStartup.startPostHogIfAllowed { _ in
            PostHogAnalytics.shared.startIfNeeded()
        }

        // Registration is asynchronous; instance arbitration has already run
        // before c11App constructs its workspace and persistence state.
        if !isRunningUnderXCTest {
            DispatchQueue.main.async { [weak self] in
                self?.scheduleLaunchServicesBundleRegistration()
            }
        }
        NSWindow.allowsAutomaticWindowTabbing = false
        disableNativeTabbingShortcut()
        installGhosttySettingsMenuItem()
        if !isRunningUnderXCTest {
            configureUserNotifications()
            installMenuBarVisibilityObserver()
            syncMenuBarExtraVisibility()
            updateController.startUpdaterIfNeeded()
        }
        titlebarAccessoryController.start()
        windowDecorationsController.start()
        installMainWindowKeyObserver()
        PanelSeenTracker.shared.install()
        FlagEvaporationController.shared.install()
        refreshGhosttyGotoSplitShortcuts()
        installGhosttyConfigObserver()
        installWindowResponderSwizzles()
        installBrowserAddressBarFocusObservers()
        installShortcutMonitor()
        installHistoryMouseButtonMonitor()
        installShortcutDefaultsObserver()
        NSApp.servicesProvider = self
#if DEBUG
        UpdateTestSupport.applyIfNeeded(to: updateController.viewModel)
        if env["CMUX_UI_TEST_MODE"] == "1" {
            let trigger = env["CMUX_UI_TEST_TRIGGER_UPDATE_CHECK"] ?? "<nil>"
            let feed = env["CMUX_UI_TEST_FEED_URL"] ?? "<nil>"
            UpdateLogStore.shared.append("ui test env: trigger=\(trigger) feed=\(feed)")
        }
        if env["CMUX_UI_TEST_TRIGGER_UPDATE_CHECK"] == "1" {
            UpdateLogStore.shared.append("ui test trigger update check detected")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                let windowIds = NSApp.windows.map { $0.identifier?.rawValue ?? "<nil>" }
                UpdateLogStore.shared.append("ui test windows: count=\(NSApp.windows.count) ids=\(windowIds.joined(separator: ","))")
                if UpdateTestSupport.performMockFeedCheckIfNeeded(on: self.updateController.viewModel) {
                    return
                }
                self.checkForUpdates(nil)
            }
        }

        // In UI tests, `WindowGroup` occasionally fails to materialize a window quickly on the VM.
        // If there are no windows shortly after launch, force-create one so XCUITest can proceed.
        if isRunningUnderXCTest {
            if let rawVariant = env["CMUX_UI_TEST_BROWSER_IMPORT_HINT_VARIANT"] {
                UserDefaults.standard.set(
                    BrowserImportHintSettings.variant(for: rawVariant).rawValue,
                    forKey: BrowserImportHintSettings.variantKey
                )
            }
            if let rawShow = env["CMUX_UI_TEST_BROWSER_IMPORT_HINT_SHOW"] {
                UserDefaults.standard.set(
                    rawShow == "1",
                    forKey: BrowserImportHintSettings.showOnBlankPanelsKey
                )
            }
            if let rawDismissed = env["CMUX_UI_TEST_BROWSER_IMPORT_HINT_DISMISSED"] {
                UserDefaults.standard.set(
                    rawDismissed == "1",
                    forKey: BrowserImportHintSettings.dismissedKey
                )
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                if NSApp.windows.isEmpty {
                    self.openNewMainWindow(nil)
                }
                self.moveUITestWindowToTargetDisplayIfNeeded()
                NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
                self.writeUITestDiagnosticsIfNeeded(stage: "afterForceWindow")
            }
            if env["CMUX_UI_TEST_BROWSER_IMPORT_HINT_OPEN_BLANK_BROWSER"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    guard let self else { return }
                    _ = self.openBrowserAndFocusAddressBar(insertAtEnd: true)
                }
            }
            if env["CMUX_UI_TEST_BROWSER_IMPORT_HINT_OPEN_SETTINGS"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                    self?.openPreferencesWindow(
                        debugSource: "uiTest.browserImportHint",
                        navigationTarget: .browser
                    )
                }
            }
            if env["CMUX_UI_TEST_BROWSER_IMPORT_AUTO_OPEN"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    BrowserDataImportCoordinator.shared.presentImportDialog()
                }
            }
        }
#endif
    }

#if DEBUG
    private func writeUITestDiagnosticsIfNeeded(stage: String) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_DIAGNOSTICS_PATH"], !path.isEmpty else { return }

        var payload = loadUITestDiagnostics(at: path)
        let isRunningUnderXCTest = isRunningUnderXCTest(env)

        let windows = NSApp.windows
        let ids = windows.map { $0.identifier?.rawValue ?? "" }.joined(separator: ",")
        let vis = windows.map { $0.isVisible ? "1" : "0" }.joined(separator: ",")
        let screenIDs = windows.map { $0.screen?.cmuxDisplayID.map(String.init) ?? "" }.joined(separator: ",")
        let targetDisplayID = env["CMUX_UI_TEST_TARGET_DISPLAY_ID"] ?? ""

        payload["stage"] = stage
        payload["pid"] = String(ProcessInfo.processInfo.processIdentifier)
        payload["bundleId"] = Bundle.main.bundleIdentifier ?? ""
        payload["isRunningUnderXCTest"] = isRunningUnderXCTest ? "1" : "0"
        payload["windowsCount"] = String(windows.count)
        payload["windowIdentifiers"] = ids
        payload["windowVisibleFlags"] = vis
        payload["windowScreenDisplayIDs"] = screenIDs
        payload["uiTestTargetDisplayID"] = targetDisplayID
        if let rawDisplayID = UInt32(targetDisplayID) {
            let screenPresent = NSScreen.screens.contains(where: { $0.cmuxDisplayID == rawDisplayID })
            let movedWindow = windows.contains(where: { $0.screen?.cmuxDisplayID == rawDisplayID })
            payload["targetDisplayPresent"] = screenPresent ? "1" : "0"
            payload["targetDisplayMoveSucceeded"] = movedWindow ? "1" : "0"
        }
        appendUITestRenderDiagnosticsIfNeeded(&payload, environment: env)
        appendUITestSocketDiagnosticsIfNeeded(&payload, environment: env)

        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func loadUITestDiagnostics(at path: String) -> [String: String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return object
    }

    private func appendUITestSocketDiagnosticsIfNeeded(
        _ payload: inout [String: String],
        environment env: [String: String]
    ) {
        guard env["CMUX_UI_TEST_SOCKET_SANITY"] == "1" else { return }

        guard let config = socketListenerConfigurationIfEnabled() else {
            payload["socketExpectedPath"] = c11Env("C11_SOCKET_PATH", in: env) ?? ""
            payload["socketMode"] = "off"
            payload["socketReady"] = "0"
            payload["socketPingResponse"] = ""
            payload["socketIsRunning"] = "0"
            payload["socketAcceptLoopAlive"] = "0"
            payload["socketPathMatches"] = "0"
            payload["socketPathExists"] = "0"
            payload["socketFailureSignals"] = "socket_disabled"
            return
        }

        let socketPath = TerminalController.shared.activeSocketPath(preferredPath: config.path)
        let health = TerminalController.shared.socketListenerHealth(expectedSocketPath: socketPath)
        let pingResponse = health.isHealthy
            ? TerminalController.probeSocketCommand("ping", at: socketPath, timeout: 1.0)
            : nil
        let isReady = health.isHealthy && pingResponse == "PONG"
        var failureSignals = health.failureSignals
        if health.isHealthy && pingResponse != "PONG" {
            failureSignals.append("ping_timeout")
        }

        payload["socketExpectedPath"] = socketPath
        payload["socketMode"] = config.mode.rawValue
        payload["socketReady"] = isReady ? "1" : "0"
        payload["socketPingResponse"] = pingResponse ?? ""
        payload["socketIsRunning"] = health.isRunning ? "1" : "0"
        payload["socketAcceptLoopAlive"] = health.acceptLoopAlive ? "1" : "0"
        payload["socketPathMatches"] = health.socketPathMatches ? "1" : "0"
        payload["socketPathExists"] = health.socketPathExists ? "1" : "0"
        payload["socketFailureSignals"] = failureSignals.joined(separator: ",")
    }

    private func appendUITestRenderDiagnosticsIfNeeded(
        _ payload: inout [String: String],
        environment env: [String: String]
    ) {
        guard env["CMUX_UI_TEST_DISPLAY_RENDER_STATS"] == "1" else { return }

        guard let renderState = currentUITestRenderDiagnostics() else {
            payload["renderStatsAvailable"] = "0"
            payload["renderTabId"] = ""
            payload["renderDrawCount"] = ""
            payload["renderPresentCount"] = ""
            payload["renderLastPresentTime"] = ""
            payload["renderWindowVisible"] = ""
            payload["renderAppIsActive"] = ""
            payload["renderDesiredFocus"] = ""
            payload["renderIsFirstResponder"] = ""
            payload["renderDiagnosticsUpdatedAt"] = String(format: "%.6f", ProcessInfo.processInfo.systemUptime)
            return
        }

        payload["renderStatsAvailable"] = "1"
        payload["renderTabId"] = renderState.panelId.uuidString
        payload["renderDrawCount"] = String(renderState.drawCount)
        payload["renderPresentCount"] = String(renderState.presentCount)
        payload["renderLastPresentTime"] = String(format: "%.6f", renderState.lastPresentTime)
        payload["renderWindowVisible"] = renderState.windowVisible ? "1" : "0"
        payload["renderAppIsActive"] = renderState.appIsActive ? "1" : "0"
        payload["renderDesiredFocus"] = renderState.desiredFocus ? "1" : "0"
        payload["renderIsFirstResponder"] = renderState.isFirstResponder ? "1" : "0"
        payload["renderDiagnosticsUpdatedAt"] = String(format: "%.6f", ProcessInfo.processInfo.systemUptime)
    }

    private func currentUITestRenderDiagnostics() -> UITestRenderDiagnosticsSnapshot? {
        guard let workspaceManager,
              let workspaceId = workspaceManager.selectedWorkspaceId,
              let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
            return nil
        }

        let terminalPanel: TerminalPanel? = {
            if let focusedPanelId = workspace.focusedPanelId,
               let terminalPanel = workspace.terminalPanel(for: focusedPanelId) {
                return terminalPanel
            }
            if let focusedTerminalPanel = workspace.focusedTerminalPanel {
                return focusedTerminalPanel
            }
            return workspace.panels.values.compactMap { $0 as? TerminalPanel }.first
        }()

        guard let terminalPanel else { return nil }
        let stats = terminalPanel.hostedView.debugRenderStats()
        return UITestRenderDiagnosticsSnapshot(
            panelId: terminalPanel.id,
            drawCount: stats.drawCount,
            presentCount: stats.presentCount,
            lastPresentTime: stats.lastPresentTime,
            windowVisible: stats.windowOcclusionVisible,
            appIsActive: stats.appIsActive,
            desiredFocus: stats.desiredFocus,
            isFirstResponder: stats.isFirstResponder
        )
    }

    private func moveUITestWindowToTargetDisplayIfNeeded(attempt: Int = 0) {
        let env = ProcessInfo.processInfo.environment
        guard let rawDisplayID = env["CMUX_UI_TEST_TARGET_DISPLAY_ID"],
              let targetDisplayID = UInt32(rawDisplayID) else {
            return
        }

        guard let screen = NSScreen.screens.first(where: { $0.cmuxDisplayID == targetDisplayID }) else {
            if attempt < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.moveUITestWindowToTargetDisplayIfNeeded(attempt: attempt + 1)
                }
            }
            self.writeUITestDiagnosticsIfNeeded(stage: "targetDisplayMissing")
            return
        }

        guard let window = NSApp.windows.first else {
            if attempt < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.moveUITestWindowToTargetDisplayIfNeeded(attempt: attempt + 1)
                }
            }
            self.writeUITestDiagnosticsIfNeeded(stage: "targetDisplayNoWindow")
            return
        }

        let visibleFrame = screen.visibleFrame
        let width = min(window.frame.width, max(visibleFrame.width - 80, 480))
        let height = min(window.frame.height, max(visibleFrame.height - 80, 360))
        let frame = NSRect(
            x: visibleFrame.midX - (width / 2),
            y: visibleFrame.midY - (height / 2),
            width: width,
            height: height
        ).integral

        window.setFrame(frame, display: true, animate: false)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        if window.screen?.cmuxDisplayID != targetDisplayID, attempt < 20 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.moveUITestWindowToTargetDisplayIfNeeded(attempt: attempt + 1)
            }
            return
        }
        self.writeUITestDiagnosticsIfNeeded(stage: "afterMoveToTargetDisplay")
    }
#endif

    func applicationDidBecomeActive(_ notification: Notification) {
        var crumbData: [String: Any] = [
            "tabCount": workspaceManager?.workspaces.count ?? 0
        ]
        if let backgroundedAt = lastBackgroundedAt {
            crumbData["seconds_since_background"] = Int(Date().timeIntervalSince(backgroundedAt))
        }
        lastBackgroundedAt = nil
        staysBehindUntilActivated = false
        sentryBreadcrumb("app.didBecomeActive", category: "lifecycle", data: crumbData)
        if TelemetrySettings.enabledForCurrentLaunch && !isRunningUnderXCTestCached {
            PostHogAnalytics.shared.trackActive(reason: "didBecomeActive")
        }

        // Offer the agent-skills install sheet on activation when a supported
        // agent (`~/.claude`, `~/.codex`, …) is detected and the bundled
        // skill set isn't installed yet. The previous trigger lived only
        // inside `openWelcomeWorkspace()` (Help → Welcome), so a fresh
        // install whose first launch ran the auto-welcome path never saw
        // the prompt. `shouldPresent()` self-suppresses across launches via
        // `cmuxAgentSkillsOnboardingShown` and within a launch via the
        // window's willClose observer, so calling on every activation is
        // safe and lets us catch users who install a supported agent after
        // c11 is already running. Skip under XCTest so a tester's `~/.claude`
        // doesn't pop a modal mid-test.
        if Self.offersSkillsOnboardingOnActivation(underXCTest: isRunningUnderXCTestCached) {
            presentAgentSkillsOnboardingIfNeeded()
        }

        guard let notificationStore else { return }
        notificationStore.handleApplicationDidBecomeActive()
        handleActivationFlagOpen(keyWindow: NSApp.keyWindow)
        guard let workspaceManager else { return }
        guard let workspaceId = workspaceManager.selectedWorkspaceId else { return }
        let surfaceId = workspaceManager.focusedSurfaceId(for: workspaceId)
        // C11H-261: returning onto a done panel marks its turn end read too (no flash).
        guard notificationStore.hasPendingNotification(forWorkspaceId: workspaceId, surfaceId: surfaceId) else { return }

        if let surfaceId,
           notificationStore.hasUnreadNotification(forWorkspaceId: workspaceId, surfaceId: surfaceId),
           let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) {
            workspace.triggerNotificationFocusFlash(panelId: surfaceId, requiresSplit: false, shouldFocus: false)
        }
        notificationStore.markRead(forWorkspaceId: workspaceId, surfaceId: surfaceId)
    }

    /// C11H-246: coming back to c11 onto a flagged panel opens it, but only
    /// the focused panel of the key terminal window. Returning to Settings,
    /// About or a debug window opens nothing.
    func handleActivationFlagOpen(keyWindow: NSWindow?) {
        guard let keyWindow,
              let target = Self.flagOpenTargetOnActivation(
                  keyWindowIdentifier: keyWindow.identifier?.rawValue,
                  keyWindowManager: contextForMainTerminalWindow(keyWindow, reindex: false)?.workspaceManager
              ) else { return }
        TerminalNotificationStore.shared.dismissFlagNotificationForOperatorOpen(
            workspaceId: target.workspaceId,
            surfaceId: target.surfaceId
        )
    }

    /// C11H-246: the panel an activation lands the operator on: the focused
    /// panel of the key window's selected workspace, and only when that key
    /// window is a main terminal window.
    static func flagOpenTargetOnActivation(
        keyWindowIdentifier: String?,
        keyWindowManager: WorkspaceManager?
    ) -> (workspaceId: UUID, surfaceId: UUID?)? {
        guard let raw = keyWindowIdentifier, raw == "cmux.main" || raw.hasPrefix("cmux.main."),
              let manager = keyWindowManager,
              let workspaceId = manager.selectedWorkspaceId else { return nil }
        return (workspaceId, manager.focusedSurfaceId(for: workspaceId))
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let quitReason = Self.currentQuitReason()
        let decision = QuitTerminalsSettings.decide(quitReason: quitReason, terminationSignal: quitByTerminationSignal)
        let bypassArmed = decision.bypassArmed
        let needsConfirmation = QuitConfirmationPolicy.shouldConfirm(
            alreadyTerminating: isTerminatingApp,
            bypassArmed: bypassArmed,
            warnEnabled: QuitWarningSettings.isEnabled(),
            quitReason: quitReason
        )
        // C11H-267: the latest quit request decides; an update relaunch that
        // answers an open sheet arrives here again with its bypass armed.
        quitEndsTerminals = decision.endsTerminals
        if let pending = pendingQuitConfirmation {
            if pending.host.attachedSheet === pending.alert.window {
                // A quit that needs no confirmation (clean restart, update
                // relaunch) answers the open sheet as Quit; anything else
                // leaves it waiting.
                if !needsConfirmation {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else {
                            pending.reply.resolve(false)
                            return
                        }
                        self.finishQuitConfirmation(pending, shouldQuit: true)
                    }
                }
                return .terminateLater
            }
            // The sheet went away with its window and never answered. Settle
            // the old request so AppKit leaves its termination wait, then
            // treat this one as new.
            finishQuitConfirmation(pending, shouldQuit: false)
        }
        if needsConfirmation, let host = quitConfirmationHostWindow() {
            return presentQuitConfirmation(on: host)
        }
        // C11H-267: a second Quit or an update relaunch during the stop joins
        // it; the stop's reply answers AppKit.
        if quitTerminalStop.state == .stopping { return .terminateLater }
        if quitEndsTerminals, quitTerminalStop.state == .idle {
            isTerminatingApp = true
            beginQuitTerminalStop { NSApp.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        }
        isTerminatingApp = true
        // C11-24 review (M1): the snapshot write happens in
        // applicationWillTerminate AFTER suspendAllAlive runs, so the
        // persisted refs carry .suspended state. The original
        // double-write here wrote .alive first, then .suspended after
        // suspend. If the OS killed the process between the two writes
        // (forced logout, low memory, sleep-killed) the on-disk
        // snapshot ended up with .alive refs and promoteToClean never
        // ran, so next launch hit the dirty path and markAllUnknown
        // turned what should have been .suspended into .unknown.
        // Single load-bearing snapshot in applicationWillTerminate.
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminatingApp = true
        // C11-779: a terminal being created reaches hc before c11 exits, or is not sent at all. Returns at once
        // when none is; a creation runs off main, so waiting here cannot hold it up.
        if let pool = HCBackendComposition.shared.pool,
           case .timedOut = BoundedLifecycleWait.run(timeout: 1.5, operation: { await pool.finishSendingCreationsForQuit() }) {
            NSLog("app.quit.creations timed_out=1")
        }
        // C11-568: count each agent's background work while it is still alive.
        writeRelaunchRecordForQuit()
        // C11-163: drain any queued events before exit so a tailing consumer
        // sees the final transitions of this instance.
        EventEmitter.shared.shutdown()
        let bundleId = Bundle.main.bundleIdentifier ?? C11Identity.releaseBundleIdentifier
        _ = persistCleanShutdownSnapshot(bundleId: bundleId)

        stopSessionAutosaveTimer()
        // C11H-23: every allocation already scheduled reaches disk before exit.
        PanelAllocationRegistry.shared.flushSynchronously()
        TerminalController.shared.stop()
        VSCodeServeWebController.shared.stop()
        BrowserProfileStore.shared.flushPendingSaves()
        TerminationTelemetry.flushIfEnabled(isEnabled: TelemetrySettings.enabledForCurrentLaunch) {
            PostHogAnalytics.shared.flush()
        }
        notificationStore?.clearAll()
        enableSuddenTerminationIfNeeded()
        LaunchSentinel.clearActive()
    }

    /// C11H-267: set by `applicationShouldTerminate` for an operator quit with
    /// Keep Terminals After Quit off; cleared by an update relaunch.
    private var quitEndsTerminals = false
    /// A TERM (the installer's update, `kill <pid>`) never ends terminals.
    private var quitByTerminationSignal = false

    private let quitTerminalStop = QuitTerminalStop()

    /// Starts the Quit's terminal stop; `reply` answers the termination when
    /// it finishes or its bound passes. Main stays free throughout. The final
    /// snapshot is still written in `applicationWillTerminate`, after it.
    private func beginQuitTerminalStop(reply: @escaping () -> Void) {
        let seconds = QuitTerminalsSettings.stopSeconds
        let deadline = HCMonotonic.deadline(after: seconds)
        let started = HCMonotonic.now
        let ender = quitTerminalEnder()
        quitTerminalStop.begin(seconds: seconds, work: { await ender.run(deadline: deadline) },
                               onFinish: { summary, timedOut in
            let elapsed = (HCMonotonic.now - started) / 1_000_000
            NSLog("app.quit.end_terminals timed_out=\(timedOut ? 1 : 0) elapsed_ms=\(elapsed) \(summary ?? "")")
            reply()
        })
    }

    /// End All's path over this install's terminals, then this app's own
    /// local cores (C11H-267).
    private func quitTerminalEnder() -> QuitTerminalEnder {
        QuitTerminalEnder(
            identities: { [weak self] in
                guard let self else { return [] }
                let (targets, panelIdentities) = self.prepareOwnedSessionsForEnd()
                return await self.resolveOwnedSessionsForEnd(targets: targets, panelIdentities: panelIdentities,
                    inventorySource: HCBackendComposition.shared.inventory).identities
            },
            requestEnd: { identities in HCSessionEnd.coordinator?.requestEnd(identities, origin: .endAll) },
            awaitEnds: { panelIDs, seconds in
                guard let coordinator = HCSessionEnd.coordinator else { return false }
                let outcomes = await coordinator.outcomes(for: panelIDs, timeout: seconds)
                return panelIDs.allSatisfy { outcomes[$0]?.isSettled == true }
            },
            stopLocalCores: { deadline in
                await HCBackendComposition.shared.pool?.stopAllForQuit(deadlineUptimeNanoseconds: deadline) ?? [:]
            })
    }

    func applicationWillResignActive(_ notification: Notification) {
        guard !isTerminatingApp else { return }
        lastBackgroundedAt = Date()
        sentryBreadcrumb("app.willResignActive", category: "lifecycle", data: [
            "tabCount": workspaceManager?.workspaces.count ?? 0
        ])
        let savedSnapshot = Self.saveSessionSnapshotOnResign {
            _ = self.saveSessionSnapshot(includeScrollback: false)
        }
#if DEBUG
        if !savedSnapshot {
            dlog("session.persistence.resign.snapshot.skipped")
        }
#endif
    }

    /// C11H-100: TERM runs the quit File > Quit runs, minus its confirmation sheet:
    /// `applicationWillTerminate` writes the final snapshot and marks the shutdown clean.
    private func quitForTerminationSignal() {
        terminationSignalQuit.received {
            NSLog("app.quit reason=sigterm")
            quitByTerminationSignal = true
            quitEndsTerminals = false
            isTerminatingApp = true
            NSApp.terminate(nil)
        }
    }

    func persistSessionForUpdateRelaunch() {
        quitEndsTerminals = false
        isTerminatingApp = true
        let bundleId = Bundle.main.bundleIdentifier ?? C11Identity.releaseBundleIdentifier
        _ = persistCleanShutdownSnapshot(bundleId: bundleId)
    }

    func finishQuitConfirmationForUpdateRelaunch() {
        quitEndsTerminals = false
        guard let pending = pendingQuitConfirmation else { return }
        // Sparkle's quit Apple Event may arrive while AppKit is already
        // waiting for this reply, without calling applicationShouldTerminate
        // again. The operator chose restart, so settle the existing request.
        finishQuitConfirmation(pending, shouldQuit: true)
    }

    // MARK: - C11-131: explicit state save + clean app restart

    /// Result of `forceSessionSave`, surfaced by the `session.save` socket
    /// verb and `c11 state save`.
    struct SessionSaveResult: Sendable {
        var snapshotPath: String
        var outPath: String?
        /// Why the `--out` copy was not written, for the CLI to print.
        var outError: String?
        var windows: Int
        var workspaces: Int
        var terminalPanels: Int
        var refs: Int
    }

    /// Force the same full-app session snapshot that autosave and terminate
    /// use, synchronously, while the app keeps running. Production cousin of
    /// the DEBUG-only `debugForceMetadataSaveAndLoad`. Does NOT touch the
    /// shutdown sentinel and does NOT suspend conversation refs — the app is
    /// still live, refs stay `.alive`. Optionally copies the canonical
    /// snapshot to `outPath` for archival or test fixtures.
    ///
    /// Returns nil only if the snapshot write fails (e.g. no windows).
    func forceSessionSave(includeScrollback: Bool, outPath: String?) -> SessionSaveResult? {
        guard let conversations = prepareConversationsForPersistence(
            includeScrollback: includeScrollback,
            suspendAlive: false
        ) else {
            return nil
        }
        let ok = saveSessionSnapshot(
            includeScrollback: includeScrollback,
            removeWhenEmpty: false,
            conversationsByPanelId: conversations,
            forceSynchronousWrite: true,
            purpose: .operatorRequested
        )
        guard ok, let canonicalURL = SessionPersistenceStore.defaultSnapshotFileURL() else {
            return nil
        }
        // Read the just-written snapshot back to compute counts and confirm
        // the on-disk artifact (parity with the canonical restore reader).
        guard let snapshot = SessionPersistenceStore.load(fileURL: canonicalURL) else {
            return nil
        }
        var workspaces = 0
        var terminalPanels = 0
        var refs = 0
        for window in snapshot.windows {
            for ws in window.workspaceManager.workspaces {
                workspaces += 1
                for panel in ws.panels where panel.type == .terminal {
                    terminalPanels += 1
                    if panel.surfaceConversations?.active != nil { refs += 1 }
                }
            }
        }
        var resolvedOut: String?
        var outError: String?
        if let outPath, !outPath.isEmpty {
            let outURL = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath)
            // The copy holds scrollback: 0600, missing folders 0700, and a
            // non-empty folder at --out is refused, never deleted (C11H-364 L16).
            // The canonical save already succeeded either way.
            do {
                let data = try Data(contentsOf: canonicalURL)
                try PrivateFileWriter.writeCopy(data, to: outURL)
                resolvedOut = outURL.path
            } catch let error as PrivateFileWriter.CopyError {
                outError = error.localizedDescription
            } catch {
                outError = String(localized: "session.save.out.failed", defaultValue: "Could not write the copy to \(outURL.path): \(error.localizedDescription)")
            }
        }
        return SessionSaveResult(
            snapshotPath: canonicalURL.path,
            outPath: resolvedOut,
            outError: outError,
            windows: snapshot.windows.count,
            workspaces: workspaces,
            terminalPanels: terminalPanels,
            refs: refs
        )
    }

    /// One-shot sentinel: when present at next launch, the restore path
    /// suppresses conversation resume (layout restores, nothing is typed
    /// into panes). Written by `performCleanRestart(resume: false)` and
    /// consumed-and-deleted in `prepareStartupSessionSnapshotIfNeeded`.
    static func restartNoResumeSentinelURL(
        bundleId: String = Bundle.main.bundleIdentifier ?? C11Identity.releaseBundleIdentifier
    ) -> URL? {
        guard let dir = ShutdownSentinel.defaultDirectory() else { return nil }
        let safe = bundleId.replacingOccurrences(
            of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression
        )
        return dir.appendingPathComponent("restart-no-resume.\(safe)", isDirectory: false)
    }

    /// The "c11 is laggy, give me a clean restart" command. Runs the full
    /// clean-shutdown choreography (suspendAllAlive → final snapshot →
    /// promoteToClean), schedules a relaunch of this exact bundle after the
    /// process exits, then terminates. Restore + resume happen via the
    /// normal launch path, so the end state is identical to a menu Quit +
    /// manual relaunch.
    ///
    /// `resume == false` writes the no-resume sentinel so the relaunch
    /// restores layout but types nothing into panes.
    func performCleanRestart(resume: Bool) {
        // C11H-267: a restart carries the operator's intent, so its quit asks
        // nothing and keeps terminals, even with Keep Terminals After Quit off
        // (also when it answers an open quit sheet).
        QuitConfirmationPolicy.armForCleanRestart()
        quitEndsTerminals = false
        isTerminatingApp = true
        let bundleId = Bundle.main.bundleIdentifier ?? C11Identity.releaseBundleIdentifier

        var noResumeByArgument = false
        if !resume {
            // The sentinel folder's rule (C11-715), never written through a
            // link. When that folder is refused, the relaunch carries the
            // operator's intent itself.
            let marked = Self.restartNoResumeSentinelURL(bundleId: bundleId).map { url in
                (try? ShutdownSentinel.prepareDirectory(url.deletingLastPathComponent())
                    .write(Data("1\n".utf8), named: url.lastPathComponent)) != nil
            } ?? false
            noResumeByArgument = !marked
        }

        _ = persistCleanShutdownSnapshot(bundleId: bundleId)

        // C11-724: a restart asked for while another app is in front comes
        // back behind it.
        scheduleSelfRelaunchAfterExit(noResume: noResumeByArgument, inBackground: !NSApp.isActive)
        stopSessionAutosaveTimer()
        // Terminate cleanly on the next runloop tick so the socket reply for
        // app.restart can flush before the process goes away.
        DispatchQueue.main.async {
            NSApp.terminate(nil)
        }
    }

    /// Passed to a relaunch whose no-resume marker could not be written.
    static let restartNoResumeArgument = "--c11-restart-no-resume"
    /// Passed to a relaunch `app.restart` made while another app was in
    /// front (C11-724): windows c11 makes before the operator next brings it
    /// forward come up behind that app.
    static let restartBehindArgument = "--c11-restart-behind"
    /// True from such a relaunch until c11 first becomes active.
    private(set) var staysBehindUntilActivated = ProcessInfo.processInfo.arguments.contains(AppDelegate.restartBehindArgument)

    /// Spawn a detached helper that waits for this process to exit, then
    /// relaunches the same bundle via LaunchServices (`open`). Detached from
    /// our process group so it survives our termination.
    private func scheduleSelfRelaunchAfterExit(noResume: Bool = false, inBackground: Bool = false) {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", Self.selfRelaunchScript(
            pid: ProcessInfo.processInfo.processIdentifier,
            bundlePath: Bundle.main.bundlePath,
            noResume: noResume,
            inBackground: inBackground
        )]
        try? helper.run()
    }

    /// The relaunch helper's shell line. `inBackground` relaunches with
    /// `open -g`, so the new c11 does not come in front of the operator's app.
    static func selfRelaunchScript(pid: Int32, bundlePath: String, noResume: Bool, inBackground: Bool) -> String {
        // Single-quote the bundle path for the shell; bundle paths never
        // contain single quotes in practice, but quote defensively.
        let quoted = "'" + bundlePath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let arguments = (inBackground ? [restartBehindArgument] : []) + (noResume ? [restartNoResumeArgument] : [])
        return "while kill -0 \(pid) 2>/dev/null; do sleep 0.1; done; /usr/bin/open -n"
            + (inBackground ? " -g" : "") + " \(quoted)"
            + (arguments.isEmpty ? "" : " --args " + arguments.joined(separator: " "))
    }

    func configure(workspaceManager: WorkspaceManager, notificationStore: TerminalNotificationStore, sidebarState: SidebarState) {
        self.workspaceManager = workspaceManager
        self.notificationStore = notificationStore
        self.sidebarState = sidebarState
        disableSuddenTerminationIfNeeded()
        installLifecycleSnapshotObserversIfNeeded()
        TerminalController.shared.setInitialSessionRestoreReady(didCompleteInitialSessionRestore)
        // Listen before ContentView registers a window and installs restored
        // terminals. Their bundled wrappers perform their ping immediately.
        if let config = socketListenerConfigurationIfEnabled() {
            TerminalController.shared.start(
                workspaceManager: workspaceManager,
                socketPath: TerminalController.shared.activeSocketPath(preferredPath: config.path),
                accessMode: config.mode
            )
        }
        prepareStartupSessionSnapshotIfNeeded()
        startSessionAutosaveTimerIfNeeded()
#if DEBUG
        setupJumpUnreadUITestIfNeeded()
        setupGotoSplitUITestIfNeeded()
        setupBonsplitTabDragUITestIfNeeded()
        setupMultiWindowNotificationsUITestIfNeeded()
        setupDisplayResolutionUITestDiagnosticsIfNeeded()

        // The listener now starts above for every launch, including XCTest
        // hosts whose SwiftUI onAppear callback is delayed or skipped.
        if isRunningUnderXCTest(ProcessInfo.processInfo.environment),
           socketListenerConfigurationIfEnabled() != nil {
            scheduleUITestSocketSanityCheckIfNeeded()
        }
#endif
    }

#if DEBUG
    private func scheduleUITestSocketSanityCheckIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_SOCKET_SANITY"] == "1" else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            guard let self else { return }
            guard let config = self.socketListenerConfigurationIfEnabled() else {
                self.writeUITestDiagnosticsIfNeeded(stage: "socketSanityDisabled")
                return
            }

            let expectedPath = TerminalController.shared.activeSocketPath(preferredPath: config.path)
            let health = TerminalController.shared.socketListenerHealth(expectedSocketPath: expectedPath)
            let pingResponse = health.isHealthy
                ? TerminalController.probeSocketCommand("ping", at: expectedPath, timeout: 1.0)
                : nil
            let isReady = health.isHealthy && pingResponse == "PONG"
            if isReady {
                self.writeUITestDiagnosticsIfNeeded(stage: "socketSanityReady")
                return
            }

            self.writeUITestDiagnosticsIfNeeded(stage: "socketSanityRestart")
            self.restartSocketListenerIfEnabled(source: "uiTest.socketSanity")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
                self?.writeUITestDiagnosticsIfNeeded(stage: "socketSanityPostRestart")
            }
        }
    }

    private func setupDisplayResolutionUITestDiagnosticsIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_DISPLAY_RENDER_STATS"] == "1" else { return }
        guard !didSetupDisplayResolutionUITestDiagnostics else { return }
        didSetupDisplayResolutionUITestDiagnostics = true

        let center = NotificationCenter.default
        let observe: (Notification.Name, String) -> Void = { [weak self] name, stage in
            guard let self else { return }
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.writeUITestDiagnosticsIfNeeded(stage: stage)
                }
            }
            self.displayResolutionUITestObservers.append(observer)
        }

        observe(NSWindow.didResizeNotification, "displayUITest.windowDidResize")
        observe(NSWindow.didMoveNotification, "displayUITest.windowDidMove")
        observe(NSWindow.didChangeScreenNotification, "displayUITest.windowDidChangeScreen")
        observe(NSWindow.didChangeBackingPropertiesNotification, "displayUITest.windowDidChangeBacking")
        observe(.terminalSurfaceDidBecomeReady, "displayUITest.terminalSurfaceDidBecomeReady")
        observe(.terminalPortalVisibilityDidChange, "displayUITest.terminalPortalVisibilityDidChange")

        writeUITestDiagnosticsIfNeeded(stage: "displayUITest.setup")
    }
#endif

    private func prepareStartupSessionSnapshotIfNeeded() {
        guard !didPrepareStartupSessionSnapshot else { return }
        didPrepareStartupSessionSnapshot = true
        defer {
            if !isRunningUnderXCTestCached {
                JournalCoordinator.shared.start { panel, snap, boundary, eventID in
                    PanelLivenessDeriver.onJournalProjection(panelID: panel, snapshot: snap, boundary: boundary)
                    FeedProjectionBridge.shared.noteJournal(panelID: panel, snapshot: snap, eventID: eventID)
                }
                // This startup path runs on main. Seed flags that already exist; later publishes hop off main.
                MainActor.assumeIsolated {
                    FeedProjectionBridge.shared.replaceAttention(Array(PanelAttentionIndex.shared.snapshots.values))
                }
            }
        }
        // C11-131: this can run before `applicationDidFinishLaunching` under
        // the SwiftUI lifecycle (configure → prepare is view-driven). Arm the
        // shutdown sentinel here too so `priorShutdownAtLaunch` is the real
        // prior-shutdown decision, not the default `.missing`, before the
        // dirty-recovery branch below consumes it. Idempotent.
        armShutdownSentinelIfNeeded()
        guard SessionRestorePolicy.shouldAttemptRestore() else {
            JournalCoordinator.shared.startupSeedReady()
            JournalCoordinator.shared.startupPanelsReady()
            recordResolvedResumeRecoveryMode(.noResume)
            return
        }
        let snapshot = SessionPersistenceStore.load(
            historyFileURL: SessionPersistenceStore.startupHistoryRestoreURL()
        ).map {
            SessionRestoreNormalization.prepareStartupSnapshot($0)
        }
        startupSessionSnapshot = snapshot

        // Resolve the one-shot policy before any slow work. The shared
        // decision engine applies it to every panel whatever the audit does.
        // A marker in a folder c11 would not write to (C11-715) decides
        // nothing; it is looked for and removed in the folder checked (C11-716).
        let noResumeName = Self.restartNoResumeSentinelURL()?.lastPathComponent
        let noResumeFolder = Self.restartNoResumeSentinelURL().flatMap {
            try? ShutdownSentinel.openDirectoryForReading($0.deletingLastPathComponent())
        }
        let noResumeMarked = noResumeName.map { noResumeFolder?.contains($0) == true } ?? false
        // C11H-38: resume is the default and nothing is asked. Option held
        // (or "On launch" = ask) offers the choice for ended conversations;
        // "Start fresh" (Option and Shift) restores nothing and sends running
        // terminals to Recovered. `C11_QA_LAUNCH` overrides both.
        let launchModifiers = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let decision = LaunchResumePicker.decide(
            qa: QALaunchPolicy.current(),
            persisted: LaunchResumePolicy.current(),
            optionHeld: launchModifiers.contains(.option),
            shiftHeld: launchModifiers.contains(.shift)
        )
        launchResumeDecision = decision
        let hadPreviousSession = snapshot?.windows
            .contains(where: { !$0.workspaceManager.workspaces.isEmpty }) ?? false
        LaunchResumeReport.shared.begin(decision, hadPreviousSession: hadPreviousSession)
        if case .ask = decision { LaunchResumeGate.shared.begin(asking: true) } else { LaunchResumeGate.shared.begin(asking: false) }
        var noResumeForLaunch = false
        if case .startFresh = decision { noResumeForLaunch = true }
        let explicitNoResume = noResumeForLaunch
            || CommandLine.arguments.contains(Self.restartNoResumeArgument)
            || noResumeMarked
        if noResumeMarked, let noResumeName {
            noResumeFolder?.remove(named: noResumeName)
        }
        let mode = ShutdownSentinel.resolveRecoveryMode(
            explicitNoResume: explicitNoResume,
            priorShutdown: priorShutdownAtLaunch
        )
        recordResolvedResumeRecoveryMode(mode)

        let hcSession = HCBackendComposition.shared.session
        let savedHCIdentities: [HCPanelIdentity] = snapshot?.windows.flatMap { window in
            window.workspaceManager.workspaces.flatMap { workspace in
                workspace.panels.compactMap { panel -> HCPanelIdentity? in
                    guard panel.type == .terminal else { return nil }
                    return try? (panel.terminal ?? SessionTerminalPanelSnapshot()).restoredHCIdentity(
                        panelID: panel.id, backendActive: hcSession != nil)
                }
            }
        } ?? []
        let savedPersistentPanels = Set(savedHCIdentities.filter { $0.persistence == .persistent }.map(\.panelID))
        let permitsDeadProcessRecovery: @Sendable (String) -> Bool = { surfaceID in
            HCConversationRecoveryPolicy.permitsDeadProcessRecovery(
                surfaceID: surfaceID, savedPersistentPanels: savedPersistentPanels
            )
        }
        let permitsRecoveryCommit: @Sendable (String) -> Bool = { surfaceID in
            HCConversationRecoveryPolicy.permitsRecoveryCommit(
                surfaceID: surfaceID, savedPersistentPanels: savedPersistentPanels
            )
        }

        guard let snapshot, !ConversationStorePolicy.isDisabled else {
            JournalCoordinator.shared.startupSeedReady()
            JournalCoordinator.shared.startupPanelsReady()
            StartupConversationAudit.shared.beginWithoutAudit(mode: mode,
                permitsDeadProcessRecovery: permitsDeadProcessRecovery,
                permitsRecoveryCommit: permitsRecoveryCommit)
            return
        }

        // Restore the persisted activity floor before the detached scrape
        // task reads contexts. This is pure in-memory setup on the main actor.
        var activityFloor: [String: Date] = [:]
        for window in snapshot.windows {
            for ws in window.workspaceManager.workspaces {
                for panel in ws.panels where panel.type == .terminal {
                    if let ts = panel.lastActivityAt {
                        activityFloor[panel.id.uuidString] = ts
                    }
                }
            }
        }
        if !activityFloor.isEmpty {
            PanelActivityTracker.shared.seed(from: activityFloor)
        }

        // C11-468: each restored panel awaits the audit phase its own decision
        // needs (`Workspace.scheduleAgentRestart`), so main waits only for the
        // in-memory seed, and a late or failed phase writes nothing.
        let preferredConversationSocketPath = SocketControlSettings.socketPath()
        let audit = StartupConversationAudit.shared
        var auditEnvironment = StartupConversationAudit.Environment(
            store: ConversationStore.shared,
            pipeline: ScrapeCapturePipeline(scrapers: .v1(), strategies: .v1),
            registry: .v1,
            filesystem: DefaultConversationFilesystem(),
            loadLaunchBoundaries: { surfaceIds in
                CodexLaunchBoundaryMarkerStore.loadForStartup(
                    preferredSocketPath: preferredConversationSocketPath,
                    allowedSurfaceIds: surfaceIds
                )
            },
            refreshOwners: { JournalCoordinator.shared.refreshOwners() },
            classificationReady: { JournalCoordinator.shared.startupSeedReady() },
            report: { EventEmitter.shared.emitConversationStartupAudit($0) },
            permitsDeadProcessRecovery: permitsDeadProcessRecovery,
            permitsRecoveryCommit: permitsRecoveryCommit,
            reconcilePersistentTerminals: {
                guard let hcSession else { return }
                // Only the runtime owner publishes its current lifecycle.
                // A late bootstrap resolve must not overwrite a newer panel
                // attachment or replacement in HCPanelRestoreState.
                let counts = await withTaskGroup(of: String.self, returning: [String: Int].self) { group in
                    for identity in savedHCIdentities where identity.persistence == .persistent {
                        group.addTask {
                            switch await hcSession.resolve(identity) {
                            case .live: return "live"
                            case .ended: return "ended"
                            case .new, .unresolved: return "unresolved"
                            }
                        }
                    }
                    var counts: [String: Int] = [:]
                    for await state in group { counts[state, default: 0] += 1 }
                    return counts
                }
                NSLog("conversation.startup_hc_reconciled live=%d ended=%d unresolved=%d",
                    counts["live", default: 0], counts["ended", default: 0], counts["unresolved", default: 0])
            }
        )
#if DEBUG
        let qaEnvironment = ProcessInfo.processInfo.environment
        auditEnvironment.injectedScrapeDelay = qaEnvironment["C11_DEBUG_STARTUP_SCRAPE_DELAY_SECONDS"]
            .flatMap(TimeInterval.init) ?? 0
        if qaEnvironment["C11_DEBUG_STARTUP_SCRAPE_FAIL"] == "1" {
            auditEnvironment.injectedScrapeFailure = "injected by C11_DEBUG_STARTUP_SCRAPE_FAIL"
        }
#endif
        audit.begin(mode: mode, snapshot: snapshot, environment: auditEnvironment)
        // Rare startup seam: the seed is in memory only, and every store read
        // that feeds a snapshot or a resume decision awaits it. Waiting here
        // keeps restored terminals, early pushes and saves behind it; the
        // bound only guards against a wedged actor.
        let seedWaitStart = DispatchTime.now().uptimeNanoseconds
        let seedWait = BoundedLifecycleWait.run(timeout: 5.0) {
            await audit.awaitSeeded()
        }
        startupConversationSeedWaitMs = Int(
            (DispatchTime.now().uptimeNanoseconds &- seedWaitStart) / 1_000_000
        )
        audit.recordMainSeedWait(ms: startupConversationSeedWaitMs)
#if DEBUG
        if case .timedOut = seedWait {
            dlog("conversation.startup_audit seed_wait=timeout ms=\(startupConversationSeedWaitMs)")
        }
#endif
        _ = seedWait
    }

    private func persistedWindowGeometry(
        defaults: UserDefaults = .standard
    ) -> WindowGeometryPersistenceStore.Geometry? {
        WindowGeometryPersistenceStore.load(defaults: defaults)
    }

    private func persistWindowGeometry(
        frame: SessionRectSnapshot?,
        display: SessionDisplaySnapshot?,
        defaults: UserDefaults = .standard
    ) {
        guard let data = Self.encodedPersistedWindowGeometryData(frame: frame, display: display) else {
            return
        }
        WindowGeometryPersistenceStore.persist(data, defaults: defaults)
    }

    private nonisolated static func encodedPersistedWindowGeometryData(
        frame: SessionRectSnapshot?,
        display: SessionDisplaySnapshot?
    ) -> Data? {
        WindowGeometryPersistenceStore.encodedData(frame: frame, display: display)
    }

    private func persistWindowGeometry(from window: NSWindow?) {
        guard let window else { return }
        persistWindowGeometry(
            frame: SessionRectSnapshot(window.frame),
            display: displaySnapshot(for: window)
        )
    }

    private func currentDisplayGeometries() -> (
        available: [SessionDisplayGeometry],
        fallback: SessionDisplayGeometry?
    ) {
        let available = NSScreen.screens.map { screen in
            SessionDisplayGeometry(
                displayID: screen.cmuxDisplayID,
                frame: screen.frame,
                visibleFrame: screen.visibleFrame
            )
        }
        let fallback = (NSScreen.main ?? NSScreen.screens.first).map { screen in
            SessionDisplayGeometry(
                displayID: screen.cmuxDisplayID,
                frame: screen.frame,
                visibleFrame: screen.visibleFrame
            )
        }
        return (available, fallback)
    }

    private func attemptStartupSessionRestoreIfNeeded(primaryWindow: NSWindow) {
        guard !didAttemptStartupSessionRestore else { return }
        guard let primaryContext = contextForMainTerminalWindow(primaryWindow) else { return }
        if deferStartupUntilSocketIsListening({ [weak self] window in
            self?.attemptStartupSessionRestoreIfNeeded(primaryWindow: window)
        }) { return }
        didAttemptStartupSessionRestore = true
        guard !didHandleExplicitOpenIntentAtStartup else {
            finishInitialSessionReadiness()
            return
        }

        // C11H-38: the launch decision (resume by default, Option held to
        // choose, Settings "On launch") was made when the snapshot loaded;
        // here it only decides whether the snapshot is applied. The banner
        // reports and asks; it never gates restore or the socket (C11H-39).
        if !(launchResumeDecision ?? .resume).restoresSession {
            startupSessionSnapshot = nil
        }
        applyResolvedStartupSessionRestore(
            primaryWindow: primaryWindow,
            primaryContext: primaryContext
        )
    }

    /// Apply `startupSessionSnapshot` (already resolved by the launch
    /// decision) to the primary window and any additional
    /// windows the snapshot declares. Extracted from the old body of
    /// `attemptStartupSessionRestoreIfNeeded` so the picker callback
    /// has a clean continuation point.
    private func applyResolvedStartupSessionRestore(
        primaryWindow: NSWindow,
        primaryContext: MainWindowContext
    ) {
        if deferStartupUntilSocketIsListening({ [weak self] window in
            guard let self, let context = self.contextForMainTerminalWindow(window) else { return }
            self.applyResolvedStartupSessionRestore(primaryWindow: window, primaryContext: context)
        }) { return }
        // c11 (C11H-197): the entry saved with the primary window's UUID
        // restores onto it, so a window UUID never lands on other content.
        let startupSnapshot = startupSessionSnapshot.map { $0.primaryFirst(windowId: primaryContext.windowId) }
        // C11H-196: when the previous session last saved, so a host end found
        // now can say whether the Mac restarted after it.
        if let createdAt = startupSnapshot?.createdAt, createdAt > 0 {
            HCHostEndStatus.previousSessionSavedAt = Date(timeIntervalSince1970: createdAt)
        }
        // Seed all windows before the first restored native panel is made.
        // Recovery starts only after the final window has registered its panels.
        for window in startupSnapshot?.windows ?? [] {
            for workspace in window.workspaceManager.workspaces {
                for panel in workspace.panels where panel.type == .terminal {
                    if let identity = try? (panel.terminal ?? SessionTerminalPanelSnapshot())
                        .restoredHCIdentity(panelID: panel.id,
                            backendActive: HCBackendComposition.shared.session != nil) {
                        HCPanelRestoreState.shared.seed(identity)
                    }
                }
            }
        }
        let primaryWindowSnapshot = startupSnapshot?.windows.first
        if let primaryWindowSnapshot {
            PanelLineage.shared.restore(startupSnapshot?.panelLineageNodes ?? [])
            didApplyStartupPanelLineageSnapshot = true
            isApplyingStartupSessionRestore = true
            NSLog("session.restore.begin socket_listening=%d", TerminalController.shared.isListeningForStartupRestore ? 1 : 0)
#if DEBUG
            dlog(
                "session.restore.start windows=\(startupSnapshot?.windows.count ?? 0) " +
                    "primaryFrame={\(debugSessionRectDescription(primaryWindowSnapshot.frame))} " +
                    "primaryDisplay={\(debugSessionDisplayDescription(primaryWindowSnapshot.display))}"
            )
#endif
            applySessionWindowSnapshot(
                primaryWindowSnapshot,
                to: primaryContext,
                window: primaryWindow
            )
        } else {
            let displays = currentDisplayGeometries()
            let fallbackGeometry = persistedWindowGeometry()
            let restoredFrame = Self.resolvedStartupPrimaryWindowFrame(
                primarySnapshot: nil,
                fallbackFrame: fallbackGeometry?.frame,
                fallbackDisplaySnapshot: fallbackGeometry?.display,
                availableDisplays: displays.available,
                fallbackDisplay: displays.fallback
            ) ?? Self.firstLaunchPrimaryWindowFrame(
                window: primaryWindow,
                fallbackDisplay: displays.fallback
            )
            if let restoredFrame {
                primaryWindow.setFrame(restoredFrame, display: true)
            }
        }

        if let startupSnapshot {
            let additionalWindows = Array(startupSnapshot
                .windows
                .dropFirst()
                .prefix(max(0, SessionPersistencePolicy.maxWindowsPerSnapshot - 1)))
#if DEBUG
            for (index, windowSnapshot) in additionalWindows.enumerated() {
                dlog(
                    "session.restore.enqueueAdditional idx=\(index + 1) " +
                        "frame={\(debugSessionRectDescription(windowSnapshot.frame))} " +
                        "display={\(debugSessionDisplayDescription(windowSnapshot.display))}"
                )
            }
#endif
            if !additionalWindows.isEmpty {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    for windowSnapshot in additionalWindows {
                        _ = self.createMainWindow(sessionWindowSnapshot: windowSnapshot)
                    }
                    self.completeStartupSessionRestore()
                }
            } else {
                completeStartupSessionRestore()
            }
        } else {
            completeStartupSessionRestore()
        }
    }

    private func deferStartupUntilSocketIsListening(_ retry: @escaping (NSWindow) -> Void) -> Bool {
        guard socketListenerConfigurationIfEnabled() != nil,
              !TerminalController.shared.isListeningForStartupRestore else { return false }
        deferredStartupSessionRestore = retry
        NSLog("session.restore.deferred reason=socket_not_listening")
        return true
    }

    /// Called after listener recovery or an explicit change to socket mode.
    func resumeStartupSessionAfterSocketChange() {
        guard socketListenerConfigurationIfEnabled() == nil
                || TerminalController.shared.isListeningForStartupRestore,
              let retry = deferredStartupSessionRestore,
              let window = mainWindowContexts.values.compactMap(\.window).first else { return }
        // A picker parent can close while the listener is unavailable. Keep
        // the continuation until a registered window can receive the snapshot.
        deferredStartupSessionRestore = nil
        retry(window)
    }

    private func finishInitialSessionReadiness() {
        guard !didCompleteInitialSessionRestore else { return }
        didCompleteInitialSessionRestore = true
        deferredStartupSessionRestore = nil
        TerminalController.shared.setInitialSessionRestoreReady(true)
        TerminalController.shared.v2RefreshKnownRefs()
        // C11H-46: the startup graph is complete; ends deferred for it are woken.
        HCSessionEnd.keyShownByLivePanel = { [weak self] key in self?.hcKeyShownByLivePanel(key) ?? .none }
        reconcilePanelAllocationsAfterRestore()
        startHCRecoveryAfterSessionRestore()
        // C11H-246 #3: a flag still raised keeps its alert; one a previous run
        // left for a flag that is gone is removed. Ownership is read when
        // Notification Center answers; the read and removals run off main.
        TerminalNotificationStore.shared.reconcileDeliveredFlagNotifications()
        NSLog("session.restore.ready")
        // C11H-100: from here a TERM (the installer's update, `kill <pid>`) is a clean quit.
        // XCTest hosts keep TERM's default action, so a test run ends as it always did.
        if !MessagesPageWriter.isRunningUnderXCTest() {
            terminationSignalQuit.install { [weak self] in
                MainActor.assumeIsolated { self?.quitForTerminationSignal() }
            }
        }
        if let held = externalPanelLinkStartupHold.take(now: ProcessInfo.processInfo.systemUptime) {
            externalPanelLinks.receive(held.href, expiresAt: held.expiresAt)
        }
        // C11H-127: teach where terminals run, once per content version. A
        // beat after readiness so the first window is up and drawn first.
        // Tips wait until this launch has decided whether the sheet shows.
        whatsDifferentDecisionPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.presentWhatsDifferentIfNeeded()
        }
        scheduleKeptRunningTip()
    }

    /// C11H-23: the startup graph is complete in every window. Drop
    /// allocations of panels that died with the previous app, keep persistent
    /// ones that may still run, and tell the operator about anything the
    /// registry could not keep exactly.
    private func reconcilePanelAllocationsAfterRestore() {
        var livePanels: Set<UUID> = []
        var liveWorkspaces: Set<UUID> = []
        for summary in listMainWindowSummaries() {
            guard let manager = workspaceManagerFor(windowId: summary.windowId) else { continue }
            for workspace in manager.workspaces {
                liveWorkspaces.insert(workspace.id)
                livePanels.formUnion(workspace.panels.keys)
            }
        }
        let registry = PanelAllocationRegistry.shared
        registry.reconcileAfterRestore(livePanels: livePanels, liveWorkspaces: liveWorkspaces)
        presentPanelAllocationIssues(registry.takeIssues())
        // Later issues (port exhaustion, a failed write) reach the operator too.
        registry.issueSink = { [weak self] issue in
            self?.presentPanelAllocationIssues([issue])
        }
    }

    func presentPanelAllocationIssues(_ issues: [PanelAllocationIssue]) {
        guard !issues.isEmpty,
              let workspaceId = workspaceManager?.selectedWorkspaceId ?? workspaceManager?.workspaces.first?.id else { return }
        var lines: [String] = []
        for line in issues.map(PanelAllocationRegistry.operatorDescription) where !lines.contains(line) {
            lines.append(line)
        }
        notificationStore?.addNotification(
            workspaceId: workspaceId,
            surfaceId: nil,
            title: String(localized: "panelAllocations.notice.title", defaultValue: "Panel numbers"),
            subtitle: "",
            body: lines.joined(separator: "\n")
        )
    }

    /// C11H-46: every panel's UUID and every terminal key a panel holds,
    /// whether or not its hc session has registered a persistent identity.
    func hcPanelClaims() -> HCPanelClaims {
        var claims = HCPanelClaims()
        for workspace in allMainWindowWorkspaces() {
            for panel in workspace.panels.values {
                claims.panelIDs.insert(panel.id)
                guard let terminal = panel as? TerminalPanel else { continue }
                let keys = terminal.hcBoundKeys
                if keys.isEmpty { claims.keylessPanelIDs.insert(terminal.id) }
                claims.keys.formUnion(keys)
            }
        }
        return claims
    }

    /// C11H-46 backstop for explicit ends: a live panel, not being closed,
    /// still shows this terminal.
    func hcKeyShownByLivePanel(_ key: HCTerminalKey) -> HCHolderAnswer {
        // C11H-103: answer with the holder itself, so the refusal can name it.
        Workspace.hcHolder(of: key, in: allMainWindowWorkspaces()) {
            TerminalController.shared.v2PanelRef(uuid: $0) as? String
        }
    }

    private func startHCRecoveryAfterSessionRestore() {
        guard hcRecoveredTerminals == nil, let inventory = HCBackendComposition.shared.inventory else { return }
        installHCCloseTombstones()
        let recovery = HCRecoveredTerminalController(
            identities: { [weak self] in
                self?.allMainWindowWorkspaces().flatMap { workspace in
                    workspace.panels.values.compactMap { ($0 as? TerminalPanel)?.hcIdentity }
                } ?? []
            },
            unresolvedPanelIDs: { [weak self] in
                Set(self?.allMainWindowWorkspaces().flatMap { workspace in
                    workspace.panels.values.compactMap { panel -> UUID? in
                        guard let session = (panel as? TerminalPanel)?.hcSession,
                              case .unresolved = session.lifecycle else { return nil }
                        return panel.id
                    }
                } ?? [])
            },
            // C11H-103: a closed id stays closing for the rest of the run.
            closingPanelIDs: { [weak self] in
                self?.hcCloseTombstones.closingPanelIDs(pending: HCRecoveredTerminalController.pendingEndPanelIDs())
                    ?? HCRecoveredTerminalController.pendingEndPanelIDs()
            },
            claims: { [weak self] in self?.hcPanelClaims() ?? HCPanelClaims() },
            // C11H-359 (M4): a linked machine's terminal is adopted only on this
            // Mac's own creation record, read from every shard's store.
            readCreations: { await HCBackendComposition.shared.activeCreations() },
            adopt: { [weak self] recovery in self?.adoptRecoveredTerminal(recovery) }
        )
        hcRecoveredTerminals = recovery
        recovery.start(inventory: inventory)
        recovery.finishRestoring()
    }

    func hcPanelClaimsChanged() { hcRecoveredTerminals?.panelClaimsChanged() }

    /// C11H-103: a Recovered panel never replaces its missing terminal, and
    /// a closed id is never re-created by any reconcile pass.
    let hcCloseTombstones = HCCloseTombstones()
    private var didInstallHCCloseTombstones = false

    func installHCCloseTombstones() {
        guard !didInstallHCCloseTombstones else { return }
        didInstallHCCloseTombstones = true
        HCOwnerLabelSync.shared.target = { [weak self] panelID in
            guard let self else { return .gone }
            for workspace in self.allMainWindowWorkspaces() {
                guard let terminal = workspace.panels[panelID] as? TerminalPanel else { continue }
                // Its terminal is not created yet: keep the labels for later.
                guard let runtime = terminal.surface.hcSession else { return .notYet }
                guard let labeling = runtime.session as? any HCTerminalLabeling else { return .gone }
                let key: HCTerminalKey? = {
                    if case .live(let record) = runtime.lifecycle { return record.key }
                    return runtime.identity.key
                }()
                guard let key else { return .notYet }
                return .ready(key, labeling)
            }
            return .gone
        }
        HCPanelSession.mayReplaceMissingTerminal = { [weak self] panelID, workspaceID in
            guard let self else { return true }
            let inRecovered = workspaceID.flatMap { id in
                self.allMainWindowWorkspaces().first { $0.id == id }
            }?.metadata["c11h.recovered"] == "true"
            return self.hcCloseTombstones.mayReplaceMissingTerminal(panelID: panelID, inRecoveredWorkspace: inRecovered)
        }
        PanelLineage.shared.addPanelClosedForGoodObserver { [weak self] panelIDs in
            // Closes run on main; record them before any reconcile can run.
            // Restore entries leave through HCPanelRestoreState's own close
            // observer, installed at launch (C11H-114).
            let record = {
                guard let self else { return }
                self.hcCloseTombstones.noteClosedForGood(panelIDs)
            }
            if Thread.isMainThread { MainActor.assumeIsolated { record() } } else { DispatchQueue.main.async { record() } }
        }
    }

    private func adoptRecoveredTerminal(_ recovery: HCRecoveredTerminalPlanner.Recovery) {
        // C11H-260: c11 itself brings a held terminal back.
        let originScope = PanelLineage.shared.enterOrigin(.app(PanelOriginRequest.AppReason.restore))
        defer { PanelLineage.shared.exitOrigin(originScope) }
        let workspaces = allMainWindowWorkspaces()
        // An earlier adoption in this batch may already have claimed the key.
        // C11H-46: never a second panel for a held terminal or a used UUID.
        guard !workspaces.contains(where: { workspace in
            workspace.panels[recovery.identity.panelID] != nil || workspace.panels.values.contains {
                ($0 as? TerminalPanel)?.hcBoundKeys.contains(recovery.record.key) == true
            }
        }) else { return }
        HCPanelRestoreState.shared.seed(recovery.identity)
        hcCloseTombstones.noteAdopted(recovery.identity.panelID)
        // C11H-103 (L4 amendment): a terminal whose own panel is missing goes
        // home, under the amendment's six conditions; otherwise Recovered.
        var startedFresh = false
        if case .startFresh? = launchResumeDecision { startedFresh = true }
        if case .home(let homeID, let title) = HCRecoveredPlacement.destination(
            record: recovery.record, panelID: recovery.identity.panelID,
            homeEligible: recovery.homeEligible, startedFresh: startedFresh,
            workspaces: workspaces.map { ($0.id, $0.metadata["c11h.recovered"] == "true") }),
           let home = workspaces.first(where: { $0.id == homeID }),
           home.addReturningTerminal(recovery, title: title) != nil {
            HCDiagnosticRecorder.shared.record(.recoveredHome(panelID: recovery.identity.panelID,
                terminal: recovery.record.key.localAddress, workspaceID: homeID, reason: "owner_missing_from_layout"))
            NSLog("hc.recovered.home panel=%@ workspace=%@", recovery.identity.panelID.uuidString, homeID.uuidString)
            requestSessionAutosave(source: "hc.recovered.home")
            return
        }
        if let workspace = workspaces.first(where: { $0.metadata["c11h.recovered"] == "true" }),
           let area = workspace.bonsplitController.allPaneIds.first {
            guard workspace.addRecoveredTerminal(recovery, inPane: area) != nil else { return }
        } else {
            // Selection is operator-owned. Recovered is inserted in a stable
            // existing window without changing that window's selected workspace.
            guard let context = mainWindowContexts.values.sorted(by: {
                $0.windowId.uuidString < $1.windowId.uuidString
            }).first else { return }
            let workspace = context.workspaceManager.addRecoveredWorkspace(recovery)
            workspace.setOperatorMetadata(["c11h.recovered": "true"])
            workspace.setCustomTitle(String(localized: "workspace.recovered", defaultValue: "Recovered"))
        }
        LaunchResumeReport.shared.noteRecovered(panelID: recovery.identity.panelID)
        requestSessionAutosave(source: "hc.recovered")
    }

    private func completeStartupSessionRestore() {
        JournalCoordinator.shared.startupPanelsReady()
        FocusHistoryStore.shared.restore(startupSessionSnapshot?.focusHistory)
        if didApplyStartupPanelLineageSnapshot {
            let livePanelIds = Set(mainWindowContexts.values.flatMap { context in
                context.workspaceManager.workspaces.flatMap { $0.panels.keys }
            })
            PanelLineage.shared.finishRestore(livePanelIds: livePanelIds)
            PanelAttentionService.shared.releaseDelegatesWithMissingOwners(livePanelIds: livePanelIds)
            didApplyStartupPanelLineageSnapshot = false
        }
        startupSessionSnapshot = nil
        isApplyingStartupSessionRestore = false
        finishInitialSessionReadiness()
        _ = saveSessionSnapshot(includeScrollback: false)
    }

    private func applySessionWindowSnapshot(
        _ snapshot: SessionWindowSnapshot,
        to context: MainWindowContext,
        window: NSWindow?
    ) {
#if DEBUG
        dlog(
            "session.restore.apply window=\(context.windowId.uuidString.prefix(8)) " +
                "liveWin=\(window?.windowNumber ?? -1) " +
                "snapshotFrame={\(debugSessionRectDescription(snapshot.frame))} " +
                "snapshotDisplay={\(debugSessionDisplayDescription(snapshot.display))}"
        )
#endif
        // c11 (C11H-197): the saved name and theme follow the snapshot entry.
        restoreMainWindowAttributes(windowId: context.windowId, name: snapshot.name, themeName: snapshot.theme)
        window?.title = WindowAttributesStore.shared.name(for: context.windowId) ?? ""
        context.workspaceManager.restoreSessionSnapshot(snapshot.workspaceManager)
        context.sidebarState.isVisible = snapshot.sidebar.isVisible
        context.sidebarState.persistedWidth = CGFloat(
            SessionPersistencePolicy.sanitizedSidebarWidth(snapshot.sidebar.width)
        )
        context.sidebarSelectionState.selection = snapshot.sidebar.selection.sidebarSelection

        if let restoredFrame = resolvedWindowFrame(from: snapshot), let window {
            window.setFrame(restoredFrame, display: true)
#if DEBUG
            dlog(
                "session.restore.frameApplied window=\(context.windowId.uuidString.prefix(8)) " +
                    "applied={\(debugNSRectDescription(window.frame))}"
            )
#endif
        }
    }

    private func resolvedWindowFrame(from snapshot: SessionWindowSnapshot?) -> NSRect? {
        let displays = currentDisplayGeometries()
        return Self.resolvedWindowFrame(
            from: snapshot?.frame,
            display: snapshot?.display,
            availableDisplays: displays.available,
            fallbackDisplay: displays.fallback
        )
    }

    nonisolated static func firstLaunchPrimaryWindowFrame(
        window: NSWindow?,
        fallbackDisplay: SessionDisplayGeometry?
    ) -> CGRect? {
        let visibleFrame = window?.screen?.visibleFrame
            ?? fallbackDisplay?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
        guard let visibleFrame,
              visibleFrame.width.isFinite,
              visibleFrame.height.isFinite,
              visibleFrame.width > 0,
              visibleFrame.height > 0 else {
            return nil
        }
        let minWidth = CGFloat(SessionPersistencePolicy.minimumWindowWidth)
        let minHeight = CGFloat(SessionPersistencePolicy.minimumWindowHeight)
        let preferredFrame = CGRect(
            x: visibleFrame.midX - CGFloat(SessionPersistencePolicy.defaultWindowWidth) / 2,
            y: visibleFrame.midY - CGFloat(SessionPersistencePolicy.defaultWindowHeight) / 2,
            width: CGFloat(SessionPersistencePolicy.defaultWindowWidth),
            height: CGFloat(SessionPersistencePolicy.defaultWindowHeight)
        )
        return clampFrame(
            preferredFrame,
            within: visibleFrame,
            minWidth: minWidth,
            minHeight: minHeight
        ).integral
    }

    nonisolated static func resolvedStartupPrimaryWindowFrame(
        primarySnapshot: SessionWindowSnapshot?,
        fallbackFrame: SessionRectSnapshot?,
        fallbackDisplaySnapshot: SessionDisplaySnapshot?,
        availableDisplays: [SessionDisplayGeometry],
        fallbackDisplay: SessionDisplayGeometry?
    ) -> CGRect? {
        if let primary = resolvedWindowFrame(
            from: primarySnapshot?.frame,
            display: primarySnapshot?.display,
            availableDisplays: availableDisplays,
            fallbackDisplay: fallbackDisplay
        ) {
            return primary
        }

        return resolvedWindowFrame(
            from: fallbackFrame,
            display: fallbackDisplaySnapshot,
            availableDisplays: availableDisplays,
            fallbackDisplay: fallbackDisplay
        )
    }

    nonisolated static func resolvedWindowFrame(
        from frameSnapshot: SessionRectSnapshot?,
        display displaySnapshot: SessionDisplaySnapshot?,
        availableDisplays: [SessionDisplayGeometry],
        fallbackDisplay: SessionDisplayGeometry?
    ) -> CGRect? {
        guard let frameSnapshot else { return nil }
        let frame = frameSnapshot.cgRect
        guard frame.width.isFinite,
              frame.height.isFinite,
              frame.origin.x.isFinite,
              frame.origin.y.isFinite else {
            return nil
        }

        let minWidth = CGFloat(SessionPersistencePolicy.minimumWindowWidth)
        let minHeight = CGFloat(SessionPersistencePolicy.minimumWindowHeight)
        guard frame.width > 0,
              frame.height > 0 else {
            return nil
        }

        guard !availableDisplays.isEmpty else {
            return frameWithMinimumSize(frame, minWidth: minWidth, minHeight: minHeight)
        }

        if let targetDisplay = display(for: displaySnapshot, in: availableDisplays) {
            if shouldPreserveExactFrame(
                frame: frame,
                displaySnapshot: displaySnapshot,
                targetDisplay: targetDisplay,
                minWidth: minWidth,
                minHeight: minHeight
            ) {
                return frame
            }
            return resolvedWindowFrame(
                frame: frame,
                displaySnapshot: displaySnapshot,
                targetDisplay: targetDisplay,
                minWidth: minWidth,
                minHeight: minHeight
            )
        }

        if let intersectingDisplay = availableDisplays.first(where: { $0.visibleFrame.intersects(frame) }) {
            return clampFrame(
                frame,
                within: intersectingDisplay.visibleFrame,
                minWidth: minWidth,
                minHeight: minHeight
            )
        }

        guard let fallbackDisplay else { return frame }
        if let sourceReference = displaySnapshot?.visibleFrame?.cgRect ?? displaySnapshot?.frame?.cgRect {
            return remappedFrame(
                frame,
                from: sourceReference,
                to: fallbackDisplay.visibleFrame,
                minWidth: minWidth,
                minHeight: minHeight
            )
        }

        return centeredFrame(
            frame,
            in: fallbackDisplay.visibleFrame,
            minWidth: minWidth,
            minHeight: minHeight
        )
    }

    private nonisolated static func resolvedWindowFrame(
        frame: CGRect,
        displaySnapshot: SessionDisplaySnapshot?,
        targetDisplay: SessionDisplayGeometry,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> CGRect {
        if targetDisplay.visibleFrame.intersects(frame) {
            return clampFrame(
                frame,
                within: targetDisplay.visibleFrame,
                minWidth: minWidth,
                minHeight: minHeight
            )
        }

        if let sourceReference = displaySnapshot?.visibleFrame?.cgRect ?? displaySnapshot?.frame?.cgRect {
            return remappedFrame(
                frame,
                from: sourceReference,
                to: targetDisplay.visibleFrame,
                minWidth: minWidth,
                minHeight: minHeight
            )
        }

        return centeredFrame(
            frame,
            in: targetDisplay.visibleFrame,
            minWidth: minWidth,
            minHeight: minHeight
        )
    }

    private nonisolated static func display(
        for snapshot: SessionDisplaySnapshot?,
        in displays: [SessionDisplayGeometry]
    ) -> SessionDisplayGeometry? {
        guard let snapshot else { return nil }
        if let displayID = snapshot.displayID,
           let exact = displays.first(where: { $0.displayID == displayID }) {
            return exact
        }

        guard let referenceRect = (snapshot.visibleFrame ?? snapshot.frame)?.cgRect else {
            return nil
        }

        let overlaps = displays.map { display -> (display: SessionDisplayGeometry, area: CGFloat) in
            (display, intersectionArea(referenceRect, display.visibleFrame))
        }
        if let bestOverlap = overlaps.max(by: { $0.area < $1.area }), bestOverlap.area > 0 {
            return bestOverlap.display
        }

        let referenceCenter = CGPoint(x: referenceRect.midX, y: referenceRect.midY)
        return displays.min { lhs, rhs in
            let lhsDistance = distanceSquared(lhs.visibleFrame, referenceCenter)
            let rhsDistance = distanceSquared(rhs.visibleFrame, referenceCenter)
            return lhsDistance < rhsDistance
        }
    }

    private nonisolated static func remappedFrame(
        _ frame: CGRect,
        from sourceRect: CGRect,
        to targetRect: CGRect,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> CGRect {
        let source = sourceRect.standardized
        let target = targetRect.standardized
        guard source.width.isFinite,
              source.height.isFinite,
              source.width > 1,
              source.height > 1,
              target.width.isFinite,
              target.height.isFinite,
              target.width > 0,
              target.height > 0 else {
            return centeredFrame(frame, in: targetRect, minWidth: minWidth, minHeight: minHeight)
        }

        let relativeX = (frame.minX - source.minX) / source.width
        let relativeY = (frame.minY - source.minY) / source.height
        let relativeWidth = frame.width / source.width
        let relativeHeight = frame.height / source.height

        let remapped = CGRect(
            x: target.minX + (relativeX * target.width),
            y: target.minY + (relativeY * target.height),
            width: target.width * relativeWidth,
            height: target.height * relativeHeight
        )
        return clampFrame(remapped, within: target, minWidth: minWidth, minHeight: minHeight)
    }

    private nonisolated static func centeredFrame(
        _ frame: CGRect,
        in visibleFrame: CGRect,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> CGRect {
        let centered = CGRect(
            x: visibleFrame.midX - (frame.width / 2),
            y: visibleFrame.midY - (frame.height / 2),
            width: frame.width,
            height: frame.height
        )
        return clampFrame(centered, within: visibleFrame, minWidth: minWidth, minHeight: minHeight)
    }

    private nonisolated static func clampFrame(
        _ frame: CGRect,
        within visibleFrame: CGRect,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> CGRect {
        guard visibleFrame.width.isFinite,
              visibleFrame.height.isFinite,
              visibleFrame.width > 0,
              visibleFrame.height > 0 else {
            return frame
        }

        let maxWidth = max(visibleFrame.width, 1)
        let maxHeight = max(visibleFrame.height, 1)
        let widthFloor = min(minWidth, maxWidth)
        let heightFloor = min(minHeight, maxHeight)

        let width = min(max(frame.width, widthFloor), maxWidth)
        let height = min(max(frame.height, heightFloor), maxHeight)
        let maxX = visibleFrame.maxX - width
        let maxY = visibleFrame.maxY - height
        let x = min(max(frame.minX, visibleFrame.minX), maxX)
        let y = min(max(frame.minY, visibleFrame.minY), maxY)

        return CGRect(x: x, y: y, width: width, height: height)
    }

    private nonisolated static func frameWithMinimumSize(
        _ frame: CGRect,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> CGRect {
        CGRect(
            x: frame.minX,
            y: frame.minY,
            width: max(frame.width, minWidth),
            height: max(frame.height, minHeight)
        )
    }

    private nonisolated static func intersectionArea(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        let intersection = lhs.intersection(rhs)
        guard !intersection.isNull else { return 0 }
        return max(0, intersection.width) * max(0, intersection.height)
    }

    private nonisolated static func distanceSquared(_ rect: CGRect, _ point: CGPoint) -> CGFloat {
        let dx = rect.midX - point.x
        let dy = rect.midY - point.y
        return (dx * dx) + (dy * dy)
    }

    private nonisolated static func shouldPreserveExactFrame(
        frame: CGRect,
        displaySnapshot: SessionDisplaySnapshot?,
        targetDisplay: SessionDisplayGeometry,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> Bool {
        guard let displaySnapshot else { return false }
        guard let snapshotDisplayID = displaySnapshot.displayID,
              let targetDisplayID = targetDisplay.displayID,
              snapshotDisplayID == targetDisplayID else {
            return false
        }

        let visibleMatches = displaySnapshot.visibleFrame.map {
            rectApproximatelyEqual($0.cgRect, targetDisplay.visibleFrame)
        } ?? false
        let frameMatches = displaySnapshot.frame.map {
            rectApproximatelyEqual($0.cgRect, targetDisplay.frame)
        } ?? false
        guard visibleMatches || frameMatches else { return false }

        return frame.width.isFinite
            && frame.height.isFinite
            && frame.origin.x.isFinite
            && frame.origin.y.isFinite
            && frame.width >= minWidth
            && frame.height >= minHeight
    }

    private nonisolated static func rectApproximatelyEqual(
        _ lhs: CGRect,
        _ rhs: CGRect,
        tolerance: CGFloat = 1
    ) -> Bool {
        let lhsStd = lhs.standardized
        let rhsStd = rhs.standardized
        return abs(lhsStd.origin.x - rhsStd.origin.x) <= tolerance
            && abs(lhsStd.origin.y - rhsStd.origin.y) <= tolerance
            && abs(lhsStd.size.width - rhsStd.size.width) <= tolerance
            && abs(lhsStd.size.height - rhsStd.size.height) <= tolerance
    }

    private func displaySnapshot(for window: NSWindow?) -> SessionDisplaySnapshot? {
        guard let window else { return nil }
        let screen = window.screen
            ?? NSScreen.screens.first(where: { $0.frame.intersects(window.frame) })
        guard let screen else { return nil }

        return SessionDisplaySnapshot(
            displayID: screen.cmuxDisplayID,
            frame: SessionRectSnapshot(screen.frame),
            visibleFrame: SessionRectSnapshot(screen.visibleFrame)
        )
    }

    private func startSessionAutosaveTimerIfNeeded() {
        guard sessionAutosaveTimer == nil else { return }
        let env = ProcessInfo.processInfo.environment
        guard !isRunningUnderXCTest(env) else { return }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        let interval = SessionPersistencePolicy.autosaveInterval
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self,
                  Self.shouldRunSessionAutosaveTick(isTerminatingApp: self.isTerminatingApp) else {
                return
            }
            self.runSessionAutosaveTick(source: "timer")
        }
        sessionAutosaveTimer = timer
        timer.resume()
    }

    private func stopSessionAutosaveTimer() {
        sessionAutosaveTimer?.cancel()
        sessionAutosaveTimer = nil
        sessionAutosaveTickInFlight = false
        sessionAutosaveDeferredRetryPending = false
    }

    private func installLifecycleSnapshotObserversIfNeeded() {
        guard !didInstallLifecycleSnapshotObservers else { return }
        didInstallLifecycleSnapshotObservers = true

        let socketObserver = NotificationCenter.default.addObserver(
            forName: .socketListenerDidStart, object: TerminalController.shared, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.resumeStartupSessionAfterSocketChange() }
        }
        lifecycleSnapshotObservers.append(socketObserver)

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let powerOffObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isTerminatingApp = true
                _ = self.saveSessionSnapshot(includeScrollback: true, removeWhenEmpty: false)
            }
        }
        lifecycleSnapshotObservers.append(powerOffObserver)

        let sessionResignObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isTerminatingApp {
                    _ = self.saveSessionSnapshot(includeScrollback: true, removeWhenEmpty: false)
                } else {
                    _ = self.saveSessionSnapshot(includeScrollback: false)
                }
            }
        }
        lifecycleSnapshotObservers.append(sessionResignObserver)

        let didWakeObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.restartSocketListenerIfEnabled(source: "workspace.didWake")
            }
        }
        lifecycleSnapshotObservers.append(didWakeObserver)
    }

    private func socketListenerConfigurationIfEnabled() -> (mode: SocketControlMode, path: String)? {
        let raw = UserDefaults.standard.string(forKey: SocketControlSettings.appStorageKey)
            ?? SocketControlSettings.defaultMode.rawValue
        let userMode = SocketControlSettings.migrateMode(raw)
        let mode = SocketControlSettings.effectiveMode(userMode: userMode)
        guard mode != .off else { return nil }
        return (mode: mode, path: SocketControlSettings.socketPath())
    }

    private func restartSocketListenerIfEnabled(source: String) {
        guard let workspaceManager,
              let config = socketListenerConfigurationIfEnabled() else { return }
        let restartPath = TerminalController.shared.activeSocketPath(preferredPath: config.path)
        sentryBreadcrumb("socket.listener.restart", category: "socket", data: [
            "mode": config.mode.rawValue,
            "path": restartPath,
            "source": source
        ])
        TerminalController.shared.stop()
        TerminalController.shared.start(workspaceManager: workspaceManager, socketPath: restartPath, accessMode: config.mode)
    }

    private func disableSuddenTerminationIfNeeded() {
        guard !didDisableSuddenTermination else { return }
        ProcessInfo.processInfo.disableSuddenTermination()
        didDisableSuddenTermination = true
    }

    private func enableSuddenTerminationIfNeeded() {
        guard didDisableSuddenTermination else { return }
        ProcessInfo.processInfo.enableSuddenTermination()
        didDisableSuddenTermination = false
    }

    private func sessionAutosaveFingerprint(
        includeScrollback: Bool,
        conversationsByPanelId injectedConversations: [String: PanelConversations]? = nil
    ) -> Int? {
        guard !includeScrollback else { return nil }

        var hasher = Hasher()
        let contexts = mainWindowContexts.values.sorted { lhs, rhs in
            lhs.windowId.uuidString < rhs.windowId.uuidString
        }
        hasher.combine(contexts.count)

        for context in contexts.prefix(SessionPersistencePolicy.maxWindowsPerSnapshot) {
            hasher.combine(context.windowId)
            hasher.combine(context.workspaceManager.sessionAutosaveFingerprint())
            hasher.combine(context.sidebarState.isVisible)
            hasher.combine(
                Int(SessionPersistencePolicy.sanitizedSidebarWidth(Double(context.sidebarState.persistedWidth)).rounded())
            )

            switch context.sidebarSelectionState.selection {
            case .tabs:
                hasher.combine(0)
            case .notifications:
                hasher.combine(1)
            }

            if let window = context.window ?? windowForMainWindowId(context.windowId) {
                Self.hashFrame(window.frame, into: &hasher)
            } else {
                hasher.combine(-1)
            }
        }

        // C11-24: include conversation state in the fingerprint so that
        // wrapper-claim, hook-push, and tombstone events trigger an
        // autosave write. Without this, conversation activity alone never
        // changes the fingerprint, the autosave path skips with
        // `unchanged_autosave_fingerprint`, and the only persisted
        // snapshot is the one written at clean shutdown — losing every
        // ref captured in a session that ended any other way.
        if !ConversationStorePolicy.isDisabled {
            // C11-183: the autosave tick injects the conversation map it
            // already read off-main via `await`, so this hot path no longer
            // blocks main on `readConversationsByPanelIdSync`'s semaphore.
            // Synchronous callers pass nil and fall back to the sync bridge.
            let conversations = injectedConversations
                ?? Workspace.readConversationsByPanelIdSync(timeout: 0.5)
            Self.hashConversationState(conversations, into: &hasher)
        }

        return hasher.finalize()
    }

    /// C11-183: pure, order-independent hash of the conversation store's
    /// active refs, extracted so the autosave fingerprint's conversation
    /// contribution is unit-testable off-main. Only `active` refs move the
    /// hash; a change to any surface's active id/kind/state/capture source
    /// flips the fingerprint so the next tick persists (the C11-24 invariant
    /// that conversation activity — wrapper-claim / hook-push / tombstone —
    /// forces an autosave write).
    nonisolated static func hashConversationState(
        _ conversations: [String: PanelConversations],
        into hasher: inout Hasher
    ) {
        for surfaceId in conversations.keys.sorted() {
            guard let surface = conversations[surfaceId],
                  let active = surface.active else { continue }
            hasher.combine(surfaceId)
            hasher.combine(active.kind)
            hasher.combine(active.id)
            hasher.combine(active.state.rawValue)
            hasher.combine(active.capturedVia.rawValue)
        }
    }

    /// Resolve scrape-primary refs and return one completed store snapshot for
    /// a persistence boundary. Restart/termination additionally suspend live
    /// exact refs before the read. Collection errors and timeout return nil;
    /// callers must not persist/promote a clean snapshot in that case.
    private func prepareConversationsForPersistence(
        includeScrollback: Bool,
        suspendAlive: Bool,
        timeout: TimeInterval = 5.0
    ) -> [String: PanelConversations]? {
        guard !ConversationStorePolicy.isDisabled else { return [:] }

        // Capture live surface/cwd/type context on the main actor without a
        // blocking actor read. This draft is never persisted.
        guard let draft = buildSessionSnapshot(
            includeScrollback: includeScrollback,
            conversationsByPanelId: [:]
        ) else {
            return nil
        }
        let captureScope = ConversationSnapshotCaptureScope(snapshot: draft)
        let contexts = captureScope.scrapeContexts
        let pipeline = ScrapeCapturePipeline(scrapers: .v1(), strategies: .v1)
        let conversationSocketPath = TerminalController.shared.activeSocketPath(
            preferredPath: SocketControlSettings.socketPath()
        )
        let deadline = BoundedLifecycleDeadline()

        let outcome = BoundedLifecycleWait.run(timeout: timeout) {
            // Never persist an unseeded store.
            await StartupConversationAudit.shared.awaitSeeded()
            let launchBoundaries = CodexLaunchBoundaryMarkerStore.load(
                socketPath: conversationSocketPath,
                allowedSurfaceIds: captureScope.markerSurfaceIds
            )
            _ = await ConversationStore.shared.applyCodexLaunchBoundaries(
                launchBoundaries
            )
            // C11-468: collect only the panels without exact causal evidence.
            let scoped = ScrapeCaptureContext.scoped(
                contexts,
                to: await ConversationStore.shared.snapshot()
            )
            if !scoped.isEmpty {
                let batch = try await pipeline.collectCandidateBatch(
                    contexts: scoped.values.flatMap { $0 }
                )
                guard deadline.isLive else { throw CancellationError() }
                _ = await ConversationStore.shared.applyScrapeBatch(batch, pipeline: pipeline)
            }
            guard deadline.isLive else { throw CancellationError() }
            _ = await ConversationStore.shared.auditGlobalOwnership()
            if suspendAlive {
                await ConversationStore.shared.suspendAllAlive()
            }
            guard deadline.isLive else { throw CancellationError() }
            return await ConversationStore.shared.snapshot()
        }

        switch outcome {
        case .completed(let conversations):
            guard deadline.expire() else { return nil }
            return conversations
        case .failed, .timedOut:
            deadline.expire()
            return nil
        }
    }

    /// Full clean boundary: resolve, optionally quarantine, suspend, read the
    /// final actor state, durably write it, then and only then promote clean.
    @discardableResult
    /// The last main window is closing while c11 keeps running. Write its full
    /// session now, with conversations suspended the way quit does, so the kept
    /// snapshot matches what was on screen and a later quit with no windows
    /// still counts as a clean shutdown. The next window's first save replaces
    /// it.
    private func persistLastWindowSnapshot() {
        guard let conversations = prepareConversationsForPersistence(
            includeScrollback: true,
            suspendAlive: true
        ) else {
            return
        }
        didPersistLastWindowSnapshot = saveSessionSnapshot(
            includeScrollback: true,
            removeWhenEmpty: false,
            conversationsByPanelId: conversations,
            forceSynchronousWrite: true,
            purpose: .cleanShutdown
        )
    }

    private func persistCleanShutdownSnapshot(bundleId: String) -> Bool {
        if didPersistCleanShutdownSnapshot { return true }
        // Quitting with no windows: the snapshot written as the last window
        // closed is the final one, conversations already suspended.
        if mainWindowContexts.isEmpty, didPersistLastWindowSnapshot {
            guard ShutdownSentinel.promoteToClean(bundleId: bundleId) else { return false }
            didPersistCleanShutdownSnapshot = true
            return true
        }
        guard let conversations = prepareConversationsForPersistence(
            includeScrollback: true,
            suspendAlive: true
        ) else {
            return false
        }
        // C11H-101: an autosave queued before the quit must land first, or it
        // can replace this scrollback snapshot after it is written.
        sessionPersistenceQueue.sync {}
        let durableWriteCompleted = saveSessionSnapshot(
            includeScrollback: true,
            removeWhenEmpty: false,
            conversationsByPanelId: conversations,
            forceSynchronousWrite: true,
            purpose: .cleanShutdown
        )
        guard CleanPersistencePromotionPolicy.allowsPromotion(
            resolutionCompleted: true,
            finalStoreReadCompleted: true,
            durableSnapshotWriteCompleted: durableWriteCompleted
        ) else {
            return false
        }
        guard ShutdownSentinel.promoteToClean(bundleId: bundleId) else {
            return false
        }
        didPersistCleanShutdownSnapshot = true
        return true
    }

    @discardableResult
    private func saveSessionSnapshot(
        includeScrollback: Bool,
        removeWhenEmpty: Bool = false,
        conversationsByPanelId: [String: PanelConversations]? = nil,
        forceSynchronousWrite: Bool = false,
        purpose: SessionPersistenceStore.SavePurpose = .autosave
    ) -> Bool {
#if DEBUG
        if let resignSnapshotWriterOverrideForTesting {
            resignSnapshotWriterOverrideForTesting()
            return true
        }
#endif
        // A bind/listen failure must not let the launch seed overwrite the
        // pending session. Preserve it on quit as well as on autosave.
        if deferredStartupSessionRestore != nil
            || (!didCompleteInitialSessionRestore && startupSessionSnapshot != nil) { return false }
        if Self.shouldSkipSessionSaveDuringStartupRestore(
            isApplyingStartupSessionRestore: isApplyingStartupSessionRestore,
            includeScrollback: includeScrollback
        ) {
#if DEBUG
            dlog("session.save.skipped reason=startup_restore_in_progress includeScrollback=0")
#endif
            return false
        }

        let writeSynchronously = forceSynchronousWrite || Self.shouldWriteSessionSnapshotSynchronously(
            isTerminatingApp: isTerminatingApp,
            includeScrollback: includeScrollback
        )
#if DEBUG
        let timingStart = CmuxTypingTiming.start()
        defer {
            CmuxTypingTiming.logDuration(
                path: "session.saveSnapshot",
                startedAt: timingStart,
                extra: "includeScrollback=\(includeScrollback ? 1 : 0) removeWhenEmpty=\(removeWhenEmpty ? 1 : 0) sync=\(writeSynchronously ? 1 : 0)"
            )
        }
#endif

        guard let snapshot = buildSessionSnapshot(
            includeScrollback: includeScrollback,
            conversationsByPanelId: conversationsByPanelId
        ) else {
            _ = persistSessionSnapshot(
                nil,
                removeWhenEmpty: removeWhenEmpty,
                persistedGeometryData: nil,
                synchronously: writeSynchronously,
                purpose: purpose
            )
            return false
        }

        let persistedGeometryData = snapshot.windows.first.flatMap { primaryWindow in
            Self.encodedPersistedWindowGeometryData(
                frame: primaryWindow.frame,
                display: primaryWindow.display
            )
        }

#if DEBUG
        debugLogSessionSaveSnapshot(snapshot, includeScrollback: includeScrollback)
#endif
        return persistSessionSnapshot(
            snapshot,
            removeWhenEmpty: false,
            persistedGeometryData: persistedGeometryData,
            synchronously: writeSynchronously,
            purpose: purpose
        )
    }

    nonisolated static func shouldPersistSnapshotOnWindowUnregister(isTerminatingApp: Bool) -> Bool {
        !isTerminatingApp
    }

    /// Never. Closing the last window keeps the snapshot of what it held, so
    /// the next launch can still offer those workspaces back.
    nonisolated static func shouldRemoveSnapshotWhenNoWindowsRemainOnWindowUnregister(
        isTerminatingApp: Bool
    ) -> Bool {
        false
    }

    nonisolated static func shouldSkipSessionSaveDuringStartupRestore(
        isApplyingStartupSessionRestore: Bool,
        includeScrollback: Bool
    ) -> Bool {
        isApplyingStartupSessionRestore && !includeScrollback
    }

    nonisolated static func shouldRunSessionAutosaveTick(isTerminatingApp: Bool) -> Bool {
        !isTerminatingApp
    }

    nonisolated static func shouldSaveSessionSnapshotOnResign() -> Bool {
        false
    }

    /// Runtime seam used by the AppKit resign callback. Tests exercise this
    /// callback boundary so they prove whether resign actually invokes the
    /// snapshot writer, not only what a policy constant returns.
    static func saveSessionSnapshotOnResign(save: () -> Void) -> Bool {
        guard shouldSaveSessionSnapshotOnResign() else { return false }
        save()
        return true
    }

    private func remainingSessionAutosaveTypingQuietPeriod(
        nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> TimeInterval? {
        guard lastTypingActivityAt > 0 else { return nil }
        let elapsed = nowUptime - lastTypingActivityAt
        guard elapsed < Self.sessionAutosaveTypingQuietPeriod else { return nil }
        return Self.sessionAutosaveTypingQuietPeriod - elapsed
    }

    private func scheduleDeferredSessionAutosaveRetry(after delay: TimeInterval) {
        guard delay.isFinite, delay > 0 else { return }
        guard !sessionAutosaveDeferredRetryPending else { return }
        sessionAutosaveDeferredRetryPending = true
        sessionPersistenceQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.sessionAutosaveDeferredRetryPending = false
                self.runSessionAutosaveTick(source: "typingQuietRetry")
            }
        }
    }

    // MARK: - C11H-101: debounced layout save

    /// A panel was created, closed, moved or renamed. Cheap: a flag and at
    /// most one timer, no layout read, so it is safe on those paths.
    func noteLayoutChanged(source: String) {
        guard !isTerminatingApp else { return }
        layoutSaveDebouncer.request(source: source)
    }

    private func runDebouncedLayoutSave(sources: [String]) {
        guard Self.shouldRunSessionAutosaveTick(isTerminatingApp: isTerminatingApp) else { return }
        // A tick already in flight may have read the layout before this change.
        // Try again once it ends rather than dropping the request.
        guard !sessionAutosaveTickInFlight else {
            layoutSaveDebouncer.request(source: sources.first ?? "layout")
            return
        }
        sessionAutosaveForcePending = true
        runSessionAutosaveTick(source: "layout:" + sources.joined(separator: ","))
    }

    /// Asks for an autosave pass soon (the normal quiet-period and unchanged-
    /// fingerprint rules still apply). Used by layout state that changes rarely
    /// and should not wait for the next timer tick.
    func requestSessionAutosave(source: String) {
        runSessionAutosaveTick(source: source)
    }

    private func runSessionAutosaveTick(source: String) {
        guard Self.shouldRunSessionAutosaveTick(isTerminatingApp: isTerminatingApp) else { return }
        guard !sessionAutosaveTickInFlight else { return }
        if let remainingQuietPeriod = remainingSessionAutosaveTypingQuietPeriod() {
#if DEBUG
            dlog(
                "session.save.skipped reason=typing_recent includeScrollback=0 source=\(source) " +
                "retryMs=\(Int((remainingQuietPeriod * 1000).rounded()))"
            )
#endif
            scheduleDeferredSessionAutosaveRetry(after: remainingQuietPeriod)
            return
        }

        // C11-183: claim the in-flight slot synchronously (so the next timer
        // tick coalesces), then run the actual save on the main actor via an
        // async hop. The conversation-store read happens with a non-blocking
        // `await` instead of a main-thread `DispatchSemaphore.wait`, so the
        // 8 s tick no longer stalls the UI at high surface count. The
        // in-flight flag is released in `performSessionAutosaveTick`'s defer,
        // which spans the await.
        sessionAutosaveTickInFlight = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSessionAutosaveTick(source: source)
        }
    }

    private func performSessionAutosaveTick(source: String) async {
        defer { sessionAutosaveTickInFlight = false }
        persistRelaunchRefsIfChanged()

        // Non-blocking read of the *global* conversation store off the main
        // thread. Unlike the old `readConversationsByPanelIdSync` semaphore
        // wait, this never blocks main and never times out to a partial map
        // (the C11-170 "drops under load" class), so the injected snapshot
        // still carries full `surface_conversations` (C11-24).
        let conversations: [String: PanelConversations]
        if ConversationStorePolicy.isDisabled {
            conversations = [:]
        } else {
            // An unseeded store would persist every panel without its ref.
            await StartupConversationAudit.shared.awaitSeeded()
            conversations = await ConversationStore.shared.snapshot()
        }

        // State may have changed across the await (app started terminating,
        // or a synchronous save already ran).
        guard Self.shouldRunSessionAutosaveTick(isTerminatingApp: isTerminatingApp) else { return }

#if DEBUG
        // Time only the synchronous main-thread work after the await — that
        // is the "main-thread stall" the acceptance criterion targets
        // (< 100 ms at ≥150 surfaces); the await itself never blocks main.
        let timingStart = CmuxTypingTiming.start()
        let phaseStart = ProcessInfo.processInfo.systemUptime
        var fingerprintMs: Double = 0
        var saveMs: Double = 0
        defer {
            let totalMs = (ProcessInfo.processInfo.systemUptime - phaseStart) * 1000.0
            CmuxTypingTiming.logBreakdown(
                path: "session.autosaveTick.phase",
                totalMs: totalMs,
                thresholdMs: 2.0,
                parts: [
                    ("fingerprintMs", fingerprintMs),
                    ("saveMs", saveMs),
                ],
                extra: "source=\(source)"
            )
            CmuxTypingTiming.logDuration(
                path: "session.autosaveTick",
                startedAt: timingStart,
                extra: "source=\(source)"
            )
        }
#endif

        let now = Date()
#if DEBUG
        let fingerprintStart = ProcessInfo.processInfo.systemUptime
#endif
        let autosaveFingerprint = sessionAutosaveFingerprint(
            includeScrollback: false,
            conversationsByPanelId: conversations
        )
#if DEBUG
        fingerprintMs = (ProcessInfo.processInfo.systemUptime - fingerprintStart) * 1000.0
#endif
        let forced = sessionAutosaveForcePending
        sessionAutosaveForcePending = false
        if Self.shouldSkipSessionAutosaveForUnchangedFingerprint(
            forced: forced,
            isTerminatingApp: isTerminatingApp,
            includeScrollback: false,
            previousFingerprint: lastSessionAutosaveFingerprint,
            currentFingerprint: autosaveFingerprint,
            lastPersistedAt: lastSessionAutosavePersistedAt,
            now: now
        ) {
#if DEBUG
            dlog(
                "session.save.skipped reason=unchanged_autosave_fingerprint includeScrollback=0 source=\(source)"
            )
#endif
            return
        }

#if DEBUG
        let saveStart = ProcessInfo.processInfo.systemUptime
#endif
        _ = saveSessionSnapshot(includeScrollback: false, conversationsByPanelId: conversations)
#if DEBUG
        saveMs = (ProcessInfo.processInfo.systemUptime - saveStart) * 1000.0
#endif
        updateSessionAutosaveSaveState(
            includeScrollback: false,
            persistedAt: now,
            fingerprint: autosaveFingerprint
        )
    }

    fileprivate func recordTypingActivity() {
        lastTypingActivityAt = ProcessInfo.processInfo.systemUptime
    }

    nonisolated static func shouldWriteSessionSnapshotSynchronously(
        isTerminatingApp: Bool,
        includeScrollback: Bool
    ) -> Bool {
        isTerminatingApp && includeScrollback
    }

    nonisolated static func shouldSkipSessionAutosaveForUnchangedFingerprint(
        forced: Bool = false,
        isTerminatingApp: Bool,
        includeScrollback: Bool,
        previousFingerprint: Int?,
        currentFingerprint: Int?,
        lastPersistedAt: Date,
        now: Date,
        maximumAutosaveSkippableInterval: TimeInterval = 60
    ) -> Bool {
        // C11H-101: a debounced layout save writes even when nothing the
        // fingerprint hashes moved (a panel rename changes no count).
        guard !forced,
              !isTerminatingApp,
              !includeScrollback,
              let previousFingerprint,
              let currentFingerprint,
              previousFingerprint == currentFingerprint else {
            return false
        }

        return now.timeIntervalSince(lastPersistedAt) < maximumAutosaveSkippableInterval
    }

    private func updateSessionAutosaveSaveState(
        includeScrollback: Bool,
        persistedAt: Date,
        fingerprint: Int?
    ) {
        guard !isTerminatingApp, !includeScrollback else { return }
        lastSessionAutosaveFingerprint = fingerprint
        lastSessionAutosavePersistedAt = persistedAt
    }

    private nonisolated static func hashFrame(_ frame: NSRect, into hasher: inout Hasher) {
        let standardized = frame.standardized
        let quantized = [
            standardized.origin.x,
            standardized.origin.y,
            standardized.size.width,
            standardized.size.height,
        ].map { Int(($0 * 2).rounded()) }
        quantized.forEach { hasher.combine($0) }
    }

    private func persistSessionSnapshot(
        _ snapshot: AppSessionSnapshot?,
        removeWhenEmpty: Bool,
        persistedGeometryData: Data?,
        synchronously: Bool,
        purpose: SessionPersistenceStore.SavePurpose
    ) -> Bool {
        guard snapshot != nil || removeWhenEmpty || persistedGeometryData != nil else { return false }

        // c11 (C11H-197): write the geometry default here, on main. Written
        // from the persistence queue, its didChange notification waits for the
        // `.main` UserDefaults observers while a quit holds main in a sync wait
        // on that queue: a deadlock on Quit right after a window moved.
        if let persistedGeometryData {
            WindowGeometryPersistenceStore.persist(persistedGeometryData)
        }
        // c11 (C11H-197): the next launch's primary window takes the UUID of
        // the first window in the snapshot written now (on main, as above).
        PrimaryWindowIdentity.remember(snapshot?.windows.first?.windowId)
        let writeBlock = { () -> Bool in
            if let snapshot {
                return SessionPersistenceStore.save(snapshot, purpose: purpose)
            } else if removeWhenEmpty {
                SessionPersistenceStore.removeSnapshot()
            }
            return true
        }

        if synchronously {
            return writeBlock()
        } else {
            sessionPersistenceQueue.async { _ = writeBlock() }
            return true
        }
    }

    /// Window order used by `buildSessionSnapshot`: key window first, then by
    /// window id. Snapshot windows carry no id, so anything that pairs
    /// snapshot windows back to live windows by position must use this same
    /// ordering.
    private func sessionSnapshotOrderedWindowContexts() -> [MainWindowContext] {
        mainWindowContexts.values.sorted { lhs, rhs in
            let lhsWindow = lhs.window ?? windowForMainWindowId(lhs.windowId)
            let rhsWindow = rhs.window ?? windowForMainWindowId(rhs.windowId)
            let lhsIsKey = lhsWindow?.isKeyWindow ?? false
            let rhsIsKey = rhsWindow?.isKeyWindow ?? false
            if lhsIsKey != rhsIsKey {
                return lhsIsKey && !rhsIsKey
            }
            return lhs.windowId.uuidString < rhs.windowId.uuidString
        }
    }

    private func buildSessionSnapshot(
        includeScrollback: Bool,
        conversationsByPanelId injectedConversations: [String: PanelConversations]? = nil
    ) -> AppSessionSnapshot? {
        let contexts = sessionSnapshotOrderedWindowContexts()

        guard !contexts.isEmpty else { return nil }

        // C11-170: read the *global* conversation store exactly once for the
        // whole save, then inject the same map into every window/workspace.
        // The store snapshot spans all panels regardless of workspace, so the
        // previous per-workspace read (`Workspace.sessionSnapshot` self-read)
        // fired N independent `Task.detached` + 2s-semaphore round-trips on
        // main — N timeout dice-rolls where one loss under load dropped a
        // workspace's `surface_conversations`. One read collapses N rolls into
        // one and cuts main-thread blocking on save from up-to-N×2s to ≤2s.
        // (`readConversationsByPanelIdSync` already short-circuits to `[:]`
        // when the store is disabled, before spawning the detached read.)
        //
        // C11-183: the recurring autosave tick now reads the store off-main
        // via `await` and injects the map here, so the hot path never blocks
        // main on the semaphore. Synchronous callers (termination, power-off,
        // window unregister) pass nil and keep the sync bridge — blocking is
        // acceptable there (rare, one-shot, correct when the app is dying).
        // C11-468: a read that did not complete skips this save; persisting an
        // empty map would erase every panel's ref.
        guard let conversationsByPanelId = injectedConversations
            ?? Workspace.readConversationsByPanelIdSyncIfCompleted() else {
#if DEBUG
            dlog("session.save.skipped reason=conversation_store_read_timeout")
#endif
            return nil
        }

        let windows: [SessionWindowSnapshot] = contexts
            .prefix(SessionPersistencePolicy.maxWindowsPerSnapshot)
            .map { context in
                let window = context.window ?? windowForMainWindowId(context.windowId)
                return SessionWindowSnapshot(
                    frame: window.map { SessionRectSnapshot($0.frame) },
                    display: displaySnapshot(for: window),
                    workspaceManager: context.workspaceManager.sessionSnapshot(
                        includeScrollback: includeScrollback,
                        conversationsByPanelId: conversationsByPanelId
                    ),
                    sidebar: SessionSidebarSnapshot(
                        isVisible: context.sidebarState.isVisible,
                        selection: SessionSidebarSelection(selection: context.sidebarSelectionState.selection),
                        width: SessionPersistencePolicy.sanitizedSidebarWidth(Double(context.sidebarState.persistedWidth))
                    ),
                    // c11 (C11H-197)
                    windowId: context.windowId.uuidString,
                    name: WindowAttributesStore.shared.name(for: context.windowId),
                    theme: WindowAttributesStore.shared.themeName(for: context.windowId)
                )
            }

        guard !windows.isEmpty else { return nil }
        return AppSessionSnapshot(
            version: SessionSnapshotSchema.currentVersion,
            createdAt: Date().timeIntervalSince1970,
            windows: windows,
            focusHistory: FocusHistoryStore.shared.snapshot(),
            panelLineageNodes: PanelLineage.shared.snapshot()
        )
    }

#if DEBUG
    private func debugLogSessionSaveSnapshot(
        _ snapshot: AppSessionSnapshot,
        includeScrollback: Bool
    ) {
        dlog(
            "session.save includeScrollback=\(includeScrollback ? 1 : 0) " +
                "windows=\(snapshot.windows.count)"
        )
        for (index, windowSnapshot) in snapshot.windows.enumerated() {
            let workspaceCount = windowSnapshot.workspaceManager.workspaces.count
            let selectedWorkspace = windowSnapshot.workspaceManager.selectedWorkspaceIndex.map(String.init) ?? "nil"
            dlog(
                "session.save.window idx=\(index) " +
                    "frame={\(debugSessionRectDescription(windowSnapshot.frame))} " +
                    "display={\(debugSessionDisplayDescription(windowSnapshot.display))} " +
                    "workspaces=\(workspaceCount) selected=\(selectedWorkspace)"
            )
        }
    }

    private func debugSessionRectDescription(_ rect: SessionRectSnapshot?) -> String {
        guard let rect else { return "nil" }
        return "x=\(debugSessionNumber(rect.x)) y=\(debugSessionNumber(rect.y)) " +
            "w=\(debugSessionNumber(rect.width)) h=\(debugSessionNumber(rect.height))"
    }

    private func debugNSRectDescription(_ rect: NSRect?) -> String {
        guard let rect else { return "nil" }
        return "x=\(debugSessionNumber(Double(rect.origin.x))) " +
            "y=\(debugSessionNumber(Double(rect.origin.y))) " +
            "w=\(debugSessionNumber(Double(rect.size.width))) " +
            "h=\(debugSessionNumber(Double(rect.size.height)))"
    }

    private func debugSessionDisplayDescription(_ display: SessionDisplaySnapshot?) -> String {
        guard let display else { return "nil" }
        let displayIdText = display.displayID.map(String.init) ?? "nil"
        return "id=\(displayIdText) " +
            "frame={\(debugSessionRectDescription(display.frame))} " +
            "visible={\(debugSessionRectDescription(display.visibleFrame))}"
    }

    private func debugSessionNumber(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    /// DEBUG-only helper for Tier 1 Phase 2 socket tests: force a
    /// synchronous session snapshot write to disk, clear in-memory
    /// `SurfaceMetadataStore` entries for every currently-open surface,
    /// then reload the snapshot from disk and replay metadata back into
    /// the store. Proves actual on-disk round-trip (not just in-memory
    /// encode/decode) for tests_v2/test_metadata_persistence.py.
    ///
    /// Returns true on success. Safe to call on a live window — only
    /// touches `SurfaceMetadataStore`; panels, layouts, and all other
    /// workspace state remain untouched.
    func debugForceMetadataSaveAndLoad() -> Bool {
        // 1. Force a synchronous disk write of the live state. Without
        // `forceSynchronousWrite` the write is queued on
        // `sessionPersistenceQueue` and step 2 would read the previous
        // on-disk snapshot.
        let saved = saveSessionSnapshot(
            includeScrollback: false,
            removeWhenEmpty: false,
            forceSynchronousWrite: true, purpose: .operatorRequested
        )
        guard saved else {
            dlog("debug.session.save_and_load step=save result=failed")
            return false
        }

        // 2. Load the snapshot back from disk. If the file is missing
        // (rollback env var set → we still wrote, but workspace.metadata
        // persistence is separate from surface metadata — this method
        // remains usable) we treat it as a recoverable no-op.
        guard let loaded = SessionPersistenceStore.load() else {
            dlog("debug.session.save_and_load step=load result=not_found")
            return false
        }

        // 3. Walk live (window, workspace) pairs and match each
        // corresponding snapshot workspace by index; workspace IDs are
        // not re-serialized in the snapshot so index-matching is the
        // most robust way to pair them. For each panel in the snapshot,
        // clear the live store entry and replay persisted metadata.
        for (windowIdx, windowSnapshot) in loaded.windows.enumerated() {
            // Same ordering the save used (key window first), so snapshot
            // window N pairs with live window N.
            let contexts = sessionSnapshotOrderedWindowContexts()
            guard windowIdx < contexts.count else { continue }
            let context = contexts[windowIdx]
            for (wsIdx, wsSnapshot) in windowSnapshot.workspaceManager.workspaces.enumerated() {
                guard wsIdx < context.workspaceManager.workspaces.count else { continue }
                let workspace = context.workspaceManager.workspaces[wsIdx]
                // Clear every live surface- and pane-layer entry on this
                // workspace so the only surviving data path is "loaded from
                // disk".
                for panelId in workspace.panels.keys {
                    PanelMetadataStore.shared.removeSurface(
                        workspaceId: workspace.id,
                        surfaceId: panelId
                    )
                }
                // CMUX-11 Phase 3: pane arm. Walk live pane IDs (not just the
                // snapshot's, for symmetry with the surface-arm loop above).
                let livePaneIds = workspace.bonsplitController.allPaneIds.map { $0.id }
                for paneId in livePaneIds {
                    AreaMetadataStore.shared.removeArea(
                        workspaceId: workspace.id,
                        paneId: paneId
                    )
                }

                // Replay persisted metadata from the snapshot.
                for panelSnapshot in wsSnapshot.panels {
                    guard let persistedValues = panelSnapshot.metadata else { continue }
                    let values = PersistedMetadataBridge.decodeValues(persistedValues)
                    let sources = PersistedMetadataBridge.decodeSources(
                        panelSnapshot.metadataSources ?? [:]
                    )
                    PanelMetadataStore.shared.restoreFromSnapshot(
                        workspaceId: workspace.id,
                        surfaceId: panelSnapshot.id,
                        values: values,
                        sources: sources
                    )
                    PanelAttentionService.shared.syncFromMetadata(
                        workspaceId: workspace.id,
                        surfaceId: panelSnapshot.id
                    )
                }

                // CMUX-11 Phase 3: same replay for `PaneMetadataStore`. The
                // debug rail does not rebuild the bonsplit layout, so live
                // pane UUIDs are unchanged from the snapshot — no old→new
                // remap needed. Walk the layout tree and restore under each
                // pane's original UUID.
                let paneSnapshots = collectPaneLayoutSnapshots(wsSnapshot.layout)
                for paneSnapshot in paneSnapshots {
                    guard let paneUUID = paneSnapshot.id,
                          let persistedValues = paneSnapshot.metadata else { continue }
                    let values = PersistedMetadataBridge.decodeValues(persistedValues)
                    let sources = PersistedMetadataBridge.decodeSources(
                        paneSnapshot.metadataSources ?? [:]
                    )
                    AreaMetadataStore.shared.restoreFromSnapshot(
                        workspaceId: workspace.id,
                        paneId: paneUUID,
                        values: values,
                        sources: sources
                    )
                }
            }
        }
        dlog("debug.session.save_and_load step=done windows=\(loaded.windows.count)")
        return true
    }

    /// CMUX-11 Phase 3: flatten a `SessionWorkspaceLayoutSnapshot` tree into
    /// the leaf `SessionPaneLayoutSnapshot`s. Used by the debug round-trip
    /// rail to walk persisted pane metadata without re-creating the layout.
    private func collectPaneLayoutSnapshots(
        _ node: SessionWorkspaceLayoutSnapshot
    ) -> [SessionAreaLayoutSnapshot] {
        switch node {
        case .pane(let pane):
            return [pane]
        case .split(let split):
            return collectPaneLayoutSnapshots(split.first)
                + collectPaneLayoutSnapshots(split.second)
        }
    }
#endif

    private func notifyMainWindowContextsDidChange() {
        WorkspaceCaptainCoordinator.shared.invalidate()
        NotificationCenter.default.post(name: .mainWindowContextsDidChange, object: self)
    }

    /// Register a terminal window with the AppDelegate so menu commands and socket control
    /// can target whichever window is currently active.
    func registerMainWindow(
        _ window: NSWindow,
        windowId: UUID,
        workspaceManager: WorkspaceManager,
        sidebarState: SidebarState,
        sidebarSelectionState: SidebarSelectionState
    ) {
        _ = TerminalController.shared.v2EnsureHandleRef(kind: .window, uuid: windowId)
        knownWorkspaceManagers[ObjectIdentifier(workspaceManager)] = WeakWorkspaceManagerReference(workspaceManager)
        workspaceManager.window = window
        installMainWindowCloseGuard(on: window)

        let key = ObjectIdentifier(window)
        #if DEBUG
        let priorManagerToken = debugManagerToken(self.workspaceManager)
        #endif
        if let existing = mainWindowContexts[key] {
            existing.window = window
        } else if let existing = mainWindowContexts.values.first(where: { $0.windowId == windowId }) {
            existing.window = window
            reindexMainWindowContextIfNeeded(existing, for: window)
        } else {
            didPersistLastWindowSnapshot = false
            mainWindowContexts[key] = MainWindowContext(
                windowId: windowId,
                workspaceManager: workspaceManager,
                sidebarState: sidebarState,
                sidebarSelectionState: sidebarSelectionState,
                window: window
            )
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] note in
                guard let self, let closing = note.object as? NSWindow else { return }
                self.unregisterMainWindow(closing)
            }
        }
        commandPaletteVisibilityByWindowId[windowId] = false
        commandPaletteSelectionByWindowId[windowId] = 0
        commandPaletteSnapshotByWindowId[windowId] = .empty

#if DEBUG
        dlog(
            "mainWindow.register windowId=\(String(windowId.uuidString.prefix(8))) window={\(debugWindowToken(window))} manager=\(debugManagerToken(workspaceManager)) priorActiveMgr=\(priorManagerToken) \(debugShortcutRouteSnapshot())"
        )
#endif
        notifyMainWindowContextsDidChange()
        if window.isKeyWindow {
            setActiveMainWindow(window)
        }

        attemptStartupSessionRestoreIfNeeded(primaryWindow: window)
        resumeStartupSessionAfterSocketChange()
        // C11H-417: a held end's notice waits for a window (the last one closed);
        // the next turn, once the window's workspaces are in place.
        DispatchQueue.main.async { MainActor.assumeIsolated { HCHeldEndNotices.shared.reassert() } }
        if !isTerminatingApp {
            _ = saveSessionSnapshot(includeScrollback: false)
        }
        // C11-243: a fresh window's first tab is seen without any selection event.
        PanelSeenTracker.shared.refresh()
    }

    struct MainWindowSummary {
        let windowId: UUID
        let isKeyWindow: Bool
        let isVisible: Bool
        let workspaceCount: Int
        let selectedWorkspaceId: UUID?
    }

    struct WindowMoveTarget: Identifiable {
        let windowId: UUID
        let label: String
        let workspaceManager: WorkspaceManager
        let isCurrentWindow: Bool

        var id: UUID { windowId }
    }

    struct WorkspaceMoveTarget: Identifiable {
        let windowId: UUID
        let workspaceId: UUID
        let windowLabel: String
        let workspaceTitle: String
        let workspaceManager: WorkspaceManager
        let isCurrentWindow: Bool

        var id: String { "\(windowId.uuidString):\(workspaceId.uuidString)" }
        var label: String {
            isCurrentWindow ? workspaceTitle : "\(workspaceTitle) (\(windowLabel))"
        }
    }

    /// Main terminal windows registered now (C11H-288: a terminal's end
    /// never closes the last one when that end was found at launch).
    var mainTerminalWindowCount: Int { mainWindowContexts.count }

    func listMainWindowSummaries() -> [MainWindowSummary] {
        let contexts = Array(mainWindowContexts.values)
        return contexts.map { ctx in
            let window = ctx.window ?? windowForMainWindowId(ctx.windowId)
            return MainWindowSummary(
                windowId: ctx.windowId,
                isKeyWindow: window?.isKeyWindow ?? false,
                isVisible: window?.isVisible ?? false,
                workspaceCount: ctx.workspaceManager.workspaces.count,
                selectedWorkspaceId: ctx.workspaceManager.selectedWorkspaceId
            )
        }
    }

    /// Snapshot every browser profile currently attached to a live tab across
    /// all windows. Profile clear/delete uses this on the main actor so a
    /// destructive request cannot race a tab in another workspace.
    func liveBrowserProfileIDs() -> Set<UUID> {
        Set(mainWindowContexts.values.flatMap { context in
            context.workspaceManager.workspaces.flatMap { workspace in
                workspace.panels.values.compactMap { ($0 as? BrowserPanel)?.profileID }
            }
        })
    }

    /// Return surfaces whose live, attributed agent still owns its terminal
    /// and whose ConversationStore record is an exact causal match. This is
    /// intentionally narrower than a process-table scan: a shell or a stale
    /// PID cannot claim a conversation writer.
    func liveAttributedAgentSurfaceIds(
        matching conversation: ConversationRef,
        excluding targetSurfaceId: UUID,
        conversationsBySurface: [String: PanelConversations]
    ) -> Set<UUID> {
        var result: Set<UUID> = []
        var seenManagers: Set<ObjectIdentifier> = []
        knownWorkspaceManagers = knownWorkspaceManagers.filter { $0.value.value != nil }
        let managers = knownWorkspaceManagers.values.compactMap(\.value)
            + mainWindowContexts.values.map(\.workspaceManager)
            + [workspaceManager].compactMap { $0 }

        for manager in managers where seenManagers.insert(ObjectIdentifier(manager)).inserted {
            for workspace in manager.workspaces {
                for surfaceId in workspace.panels.keys where surfaceId != targetSurfaceId {
                    guard let active = conversationsBySurface[surfaceId.uuidString]?.active,
                          active.kind == conversation.kind,
                          active.id == conversation.id,
                          active.hasCausalExactEvidence,
                          workspace.hasLiveAttributedAgentWriter(surfaceId: surfaceId) else {
                        continue
                    }
                    result.insert(surfaceId)
                }
            }
        }
        return result
    }

    func windowMoveTargets(referenceWindowId: UUID?) -> [WindowMoveTarget] {
        let orderedSummaries = orderedMainWindowSummaries(referenceWindowId: referenceWindowId)
        let labels = windowLabelsById(orderedSummaries: orderedSummaries, referenceWindowId: referenceWindowId)
        return orderedSummaries.compactMap { summary in
            guard let manager = workspaceManagerFor(windowId: summary.windowId) else { return nil }
            let label = labels[summary.windowId] ?? "Window"
            return WindowMoveTarget(
                windowId: summary.windowId,
                label: label,
                workspaceManager: manager,
                isCurrentWindow: summary.windowId == referenceWindowId
            )
        }
    }

    func workspaceMoveTargets(excludingWorkspaceId: UUID? = nil, referenceWindowId: UUID?) -> [WorkspaceMoveTarget] {
        let orderedSummaries = orderedMainWindowSummaries(referenceWindowId: referenceWindowId)
        let labels = windowLabelsById(orderedSummaries: orderedSummaries, referenceWindowId: referenceWindowId)

        var targets: [WorkspaceMoveTarget] = []
        targets.reserveCapacity(orderedSummaries.reduce(0) { partial, summary in
            partial + summary.workspaceCount
        })

        for summary in orderedSummaries {
            guard let manager = workspaceManagerFor(windowId: summary.windowId) else { continue }
            let windowLabel = labels[summary.windowId] ?? "Window"
            let isCurrentWindow = summary.windowId == referenceWindowId
            for workspace in manager.workspaces {
                if workspace.id == excludingWorkspaceId {
                    continue
                }
                targets.append(
                    WorkspaceMoveTarget(
                        windowId: summary.windowId,
                        workspaceId: workspace.id,
                        windowLabel: windowLabel,
                        workspaceTitle: workspaceDisplayName(workspace),
                        workspaceManager: manager,
                        isCurrentWindow: isCurrentWindow
                    )
                )
            }
        }

        return targets
    }

    @discardableResult
    func moveWorkspaceToWindow(workspaceId: UUID, windowId: UUID, focus: Bool = true) -> Bool {
        guard let sourceManager = workspaceManagerFor(workspaceId: workspaceId),
              let destinationManager = workspaceManagerFor(windowId: windowId) else {
            return false
        }

        if sourceManager === destinationManager {
            if focus {
                destinationManager.focusWorkspace(workspaceId, suppressFlash: true)
                _ = focusMainWindow(windowId: windowId)
                TerminalController.shared.setActiveWorkspaceManager(destinationManager)
            }
            return true
        }

        guard let workspace = sourceManager.detachWorkspace(workspaceId: workspaceId) else { return false }
        destinationManager.attachWorkspace(workspace, select: focus)

        if focus {
            _ = focusMainWindow(windowId: windowId)
            TerminalController.shared.setActiveWorkspaceManager(destinationManager)
        }
        return true
    }

    /// C11H-207: a workspace card dropped into another window's sidebar. The
    /// workspace moves whole (its id, panels, sessions, metadata and status)
    /// into `windowId`, at the slot the drop planned: `groupId` is its folder
    /// there (nil for the ungrouped lane), `before`/`after` a neighbour in it.
    /// It is selected there and that window comes forward. When it was the
    /// source window's only workspace, that window closes rather than open a
    /// fresh terminal. Operator drag path only; socket moves keep
    /// `moveWorkspaceToWindow(workspaceId:windowId:focus:)`.
    @discardableResult
    func moveWorkspaceToWindow(
        workspaceId: UUID,
        windowId: UUID,
        groupId: UUID?,
        before: UUID?,
        after: UUID?
    ) -> Bool {
        guard let sourceManager = workspaceManagerFor(workspaceId: workspaceId),
              let destinationManager = workspaceManagerFor(windowId: windowId),
              sourceManager !== destinationManager else { return false }
        if let groupId, !destinationManager.workspaceGroups.contains(where: { $0.id == groupId }) { return false }
        let sourceWindowId = self.windowId(for: sourceManager)
        let closesSource = sourceManager.workspaces.count == 1
        guard let workspace = sourceManager.detachWorkspace(
            workspaceId: workspaceId,
            replaceWhenEmpty: !closesSource
        ) else { return false }
        destinationManager.attachWorkspace(workspace, select: false)
        do {
            try destinationManager.moveWorkspaceToGroup(
                workspaceId: workspaceId, groupId: groupId, before: before, after: after
            )
        } catch {
            // It stays where attach put it: the end of its pin segment.
#if DEBUG
            dlog("sidebar.crossWindowDrop.place.fail ws=\(workspaceId.uuidString.prefix(5)) error=\(error)")
#endif
        }
        destinationManager.focusWorkspace(workspaceId, suppressFlash: true, cause: "sidebar")
        _ = focusMainWindow(windowId: windowId)
        TerminalController.shared.setActiveWorkspaceManager(destinationManager)
        if closesSource {
            if let sourceWindowId { _ = closeMainWindow(windowId: sourceWindowId) }
            // The UI assumes every window holds a workspace; one still on screen
            // (an attached sheet refused the close) gets a fresh one. A closed
            // window can still be found for a moment, so ask whether it shows.
            if sourceWindowId.flatMap({ mainWindow(for: $0) })?.isVisible == true, sourceManager.workspaces.isEmpty {
                _ = sourceManager.addWorkspace()
            }
        }
#if DEBUG
        dlog(
            "sidebar.crossWindowDrop.moved ws=\(workspaceId.uuidString.prefix(5)) " +
            "to=\(windowId.uuidString.prefix(5)) group=\(groupId?.uuidString.prefix(5) ?? "none") " +
            "closedSource=\(closesSource ? 1 : 0)"
        )
#endif
        return true
    }

    /// C11H-207: a workspace card dropped outside every c11 window opens in
    /// a new window whose top-left corner sits at the drop point (on that
    /// point's screen). A window's only workspace stays where it is.
    @discardableResult
    func tearOffWorkspaceToNewWindow(workspaceId: UUID, at screenPoint: NSPoint) -> UUID? {
        guard let sourceManager = workspaceManagerFor(workspaceId: workspaceId),
              sourceManager.workspaces.count > 1,
              let newWindowId = moveWorkspaceToNewWindow(workspaceId: workspaceId, focus: true) else {
            return nil
        }
        placeTornOffWindow(newWindowId, at: screenPoint)
#if DEBUG
        dlog("sidebar.tearOff ws=\(workspaceId.uuidString.prefix(5)) window=\(newWindowId.uuidString.prefix(5))")
#endif
        return newWindowId
    }

    /// C11H-207: a panel's tab dropped outside every c11 window opens in a
    /// new window at the drop point, as the only panel of a plain workspace
    /// there (never a welcome layout). A window's only panel stays where it is.
    @discardableResult
    func tearOffPanelToNewWindow(bonsplitTabId: UUID, at screenPoint: NSPoint) -> UUID? {
        guard let located = locateBonsplitSurface(bonsplitTabId: bonsplitTabId),
              let sourceWorkspace = located.workspaceManager.workspaces.first(where: { $0.id == located.workspaceId }) else {
            return nil
        }
        // The drag ended; nothing else will clear the source's drag state.
        sourceWorkspace.bonsplitController.endTabDrag()
        let sourceManager = located.workspaceManager
        // A workspace's only panel tears off as that workspace, so its id,
        // title, color and metadata come along.
        if sourceWorkspace.panels.count == 1 {
            return tearOffWorkspaceToNewWindow(workspaceId: sourceWorkspace.id, at: screenPoint)
        }
        // Gather the panel into a plain one-area workspace in its own window,
        // then move that workspace whole into a new window.
        let holder = sourceManager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
        let starterPanelIds = Array(holder.panels.keys)
        guard moveSurface(panelId: located.panelId, toWorkspace: holder.id, focus: false, focusWindow: false) else {
            sourceManager.closeWorkspace(holder)
            return nil
        }
        for panelId in starterPanelIds where panelId != located.panelId {
            _ = holder.closePanel(panelId, force: true)
        }
        guard let newWindowId = moveWorkspaceToNewWindow(workspaceId: holder.id, focus: true) else { return nil }
        holder.focusPanel(located.panelId)
        sourceWorkspace.reattachTerminalsAfterExternalRemoval()
        placeTornOffWindow(newWindowId, at: screenPoint)
#if DEBUG
        dlog("panel.tearOff panel=\(located.panelId.uuidString.prefix(5)) window=\(newWindowId.uuidString.prefix(5))")
#endif
        return newWindowId
    }

    /// Puts a torn-off window's top-left corner by the drop point, kept on
    /// the visible part of that point's screen.
    private func placeTornOffWindow(_ windowId: UUID, at screenPoint: NSPoint) {
        guard let window = mainWindow(for: windowId) else { return }
        let screen = NSScreen.screens.first { NSMouseInRect(screenPoint, $0.frame, false) } ?? window.screen
        var topLeft = NSPoint(x: screenPoint.x - 40, y: screenPoint.y + 12)
        if let visible = screen?.visibleFrame {
            let size = window.frame.size
            topLeft.x = min(max(topLeft.x, visible.minX), max(visible.minX, visible.maxX - size.width))
            topLeft.y = min(max(topLeft.y, visible.minY + size.height), visible.maxY)
        }
        window.setFrameTopLeftPoint(topLeft)
    }

    @discardableResult
    func moveWorkspaceToNewWindow(workspaceId: UUID, focus: Bool = true) -> UUID? {
        let windowId = createMainWindow()
        guard let destinationManager = workspaceManagerFor(windowId: windowId) else { return nil }
        let bootstrapWorkspaceId = destinationManager.workspaces.first?.id

        guard moveWorkspaceToWindow(workspaceId: workspaceId, windowId: windowId, focus: focus) else {
            _ = closeMainWindow(windowId: windowId)
            return nil
        }

        // Remove the bootstrap workspace from the new window once the moved workspace arrives.
        if let bootstrapWorkspaceId,
           bootstrapWorkspaceId != workspaceId,
           let bootstrapWorkspace = destinationManager.workspaces.first(where: { $0.id == bootstrapWorkspaceId }),
           destinationManager.workspaces.count > 1 {
            destinationManager.closeWorkspace(bootstrapWorkspace)
        }
        return windowId
    }

    func locateBonsplitSurface(bonsplitTabId: UUID) -> (windowId: UUID, workspaceId: UUID, panelId: UUID, workspaceManager: WorkspaceManager)? {
        let leafId = TabID(uuid: bonsplitTabId)
        for context in mainWindowContexts.values {
            for workspace in context.workspaceManager.workspaces {
                if let panelId = workspace.tabIdFromBonsplitTabId(leafId) {
                    return (context.windowId, workspace.id, panelId, context.workspaceManager)
                }
            }
        }
        return nil
    }

    /// Every live, mailbox-addressable surface across all windows and
    /// workspaces in this instance. A surface is addressable when it carries a
    /// `title` metadata value (the mailbox name). Reads the same
    /// `SurfaceMetadataStore` `title` the per-workspace `MailboxSurfaceResolver`
    /// uses, so global resolution matches local resolution exactly.
    ///
    /// Main-thread only: it enumerates each workspace's `@Published panels`.
    /// Callers on the socket queue must hop to main first.
    func mailboxAddressableSurfaces() -> [MailboxGlobalResolver.PanelRecord] {
        var result: [MailboxGlobalResolver.PanelRecord] = []
        for context in mainWindowContexts.values {
            for workspace in context.workspaceManager.workspaces {
                for (surfaceId, panel) in workspace.panels {
                    let (metadata, sources) = PanelMetadataStore.shared.getMetadata(
                        workspaceId: workspace.id,
                        surfaceId: surfaceId
                    )
                    let name = metadata[MetadataKey.title] as? String ?? ""
                    // Stable identities (optional): the same `mailbox.*` keys
                    // the per-workspace resolver reads, so global routing and
                    // local delivery resolve a `to` identically.
                    let address = metadata["mailbox.address"] as? String
                    let role = metadata["mailbox.role"] as? String
                    result.append(
                        MailboxGlobalResolver.PanelRecord(
                            workspaceId: workspace.id,
                            surfaceId: surfaceId,
                            name: name,
                            address: address,
                            role: role,
                            // C11H-360: a linked panel never takes a name a
                            // panel on this Mac answers to.
                            linkedMachine: (panel as? TerminalPanel)?.hcRemoteTarget?.machine,
                            titleFromOSC: MailboxPanelResolver.isOSCSource(sources[MetadataKey.title])
                        )
                    )
                }
            }
        }
        return result
    }

    @discardableResult
    func moveSurface(
        panelId: UUID,
        toWorkspace targetWorkspaceId: UUID,
        targetPane: PaneID? = nil,
        targetIndex: Int? = nil,
        splitTarget: (orientation: SplitOrientation, insertFirst: Bool)? = nil,
        focus: Bool = true,
        focusWindow: Bool = true
    ) -> Bool {
#if DEBUG
        let moveStart = ProcessInfo.processInfo.systemUptime
        let splitLabel = splitTarget.map { split in
            "\(split.orientation.rawValue):\(split.insertFirst ? 1 : 0)"
        } ?? "none"
        func elapsedMs(since start: TimeInterval) -> String {
            let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
            return String(format: "%.2f", ms)
        }
        dlog(
            "surface.move.begin panel=\(panelId.uuidString.prefix(5)) targetWs=\(targetWorkspaceId.uuidString.prefix(5)) " +
            "targetPane=\(targetPane?.id.uuidString.prefix(5) ?? "auto") targetIndex=\(targetIndex.map(String.init) ?? "nil") " +
            "split=\(splitLabel) focus=\(focus ? 1 : 0) focusWindow=\(focusWindow ? 1 : 0)"
        )
#endif
        guard let source = locateSurface(surfaceId: panelId) else {
#if DEBUG
            dlog("surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=sourcePanelNotFound elapsedMs=\(elapsedMs(since: moveStart))")
#endif
            return false
        }
        guard let sourceWorkspace = source.workspaceManager.workspaces.first(where: { $0.id == source.workspaceId }) else {
#if DEBUG
            dlog("surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=sourceWorkspaceMissing elapsedMs=\(elapsedMs(since: moveStart))")
#endif
            return false
        }
        guard let destinationManager = workspaceManagerFor(workspaceId: targetWorkspaceId) else {
#if DEBUG
            dlog("surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=destinationManagerMissing elapsedMs=\(elapsedMs(since: moveStart))")
#endif
            return false
        }
        guard let destinationWorkspace = destinationManager.workspaces.first(where: { $0.id == targetWorkspaceId }) else {
#if DEBUG
            dlog("surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=destinationWorkspaceMissing elapsedMs=\(elapsedMs(since: moveStart))")
#endif
            return false
        }
#if DEBUG
        dlog(
            "surface.move.route panel=\(panelId.uuidString.prefix(5)) sourceWs=\(sourceWorkspace.id.uuidString.prefix(5)) " +
            "sourceWin=\(source.windowId.uuidString.prefix(5)) destinationWs=\(destinationWorkspace.id.uuidString.prefix(5)) " +
            "sameWorkspace=\(destinationWorkspace.id == sourceWorkspace.id ? 1 : 0)"
        )
#endif

        let resolvedTargetPane = targetPane.flatMap { pane in
            destinationWorkspace.bonsplitController.allPaneIds.first(where: { $0 == pane })
        } ?? destinationWorkspace.bonsplitController.focusedPaneId
            ?? destinationWorkspace.bonsplitController.allPaneIds.first

        guard let resolvedTargetPane else {
#if DEBUG
            dlog(
                "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=targetPaneMissing " +
                "destinationWs=\(destinationWorkspace.id.uuidString.prefix(5)) elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return false
        }

        if destinationWorkspace.id == sourceWorkspace.id {
            if let splitTarget {
                guard let sourceBonsplitTabId = sourceWorkspace.bonsplitTabIdFromTabId(panelId),
                      sourceWorkspace.movingTabIntoSplit(
                        resolvedTargetPane,
                        orientation: splitTarget.orientation,
                        tab: sourceBonsplitTabId,
                        insertFirst: splitTarget.insertFirst
                      ) != nil else {
#if DEBUG
                    dlog(
                        "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=sameWorkspaceSplitFailed " +
                        "targetPane=\(resolvedTargetPane.id.uuidString.prefix(5)) split=\(splitLabel) " +
                        "elapsedMs=\(elapsedMs(since: moveStart))"
                    )
#endif
                    return false
                }
                if focus {
                    source.workspaceManager.focusWorkspace(sourceWorkspace.id, surfaceId: panelId, suppressFlash: true)
                }
#if DEBUG
                dlog(
                    "surface.move.end panel=\(panelId.uuidString.prefix(5)) path=sameWorkspaceSplit moved=1 " +
                    "targetPane=\(resolvedTargetPane.id.uuidString.prefix(5)) elapsedMs=\(elapsedMs(since: moveStart))"
                )
#endif
                return true
            }

            let moved = sourceWorkspace.moveSurface(
                panelId: panelId,
                toPane: resolvedTargetPane,
                atIndex: targetIndex,
                focus: focus
            )
#if DEBUG
            dlog(
                "surface.move.end panel=\(panelId.uuidString.prefix(5)) path=sameWorkspaceMove moved=\(moved ? 1 : 0) " +
                "targetPane=\(resolvedTargetPane.id.uuidString.prefix(5)) targetIndex=\(targetIndex.map(String.init) ?? "nil") " +
                "elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return moved
        }

        let sourcePane = sourceWorkspace.paneId(forPanelId: panelId)
        let sourceIndex = sourceWorkspace.indexInPane(forPanelId: panelId)
#if DEBUG
        let detachStart = ProcessInfo.processInfo.systemUptime
#endif

        guard let detached = sourceWorkspace.detachPanel(panelId: panelId) else {
#if DEBUG
            dlog(
                "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=detachFailed " +
                "elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return false
        }
#if DEBUG
        let detachMs = elapsedMs(since: detachStart)
        let attachStart = ProcessInfo.processInfo.systemUptime
#endif
        guard destinationWorkspace.attachDetachedPanel(
            detached,
            inPane: resolvedTargetPane,
            atIndex: targetIndex,
            focus: focus
        ) != nil else {
            rollbackDetachedSurface(
                detached,
                to: sourceWorkspace,
                sourcePane: sourcePane,
                sourceIndex: sourceIndex,
                focus: focus
            )
#if DEBUG
            dlog(
                "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=attachFailed " +
                "detachMs=\(detachMs) elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return false
        }
#if DEBUG
        let attachMs = elapsedMs(since: attachStart)
        var splitMs = "0.00"
#endif

        if let splitTarget {
#if DEBUG
            let splitStart = ProcessInfo.processInfo.systemUptime
#endif
            guard let movedBonsplitTabId = destinationWorkspace.bonsplitTabIdFromTabId(panelId),
                  destinationWorkspace.movingTabIntoSplit(
                    resolvedTargetPane,
                    orientation: splitTarget.orientation,
                    tab: movedBonsplitTabId,
                    insertFirst: splitTarget.insertFirst
                  ) != nil else {
                if let detachedFromDestination = destinationWorkspace.detachPanel(panelId: panelId) {
                    rollbackDetachedSurface(
                        detachedFromDestination,
                        to: sourceWorkspace,
                        sourcePane: sourcePane,
                        sourceIndex: sourceIndex,
                        focus: focus
                    )
                }
#if DEBUG
                dlog(
                    "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=postAttachSplitFailed " +
                    "detachMs=\(detachMs) attachMs=\(attachMs) elapsedMs=\(elapsedMs(since: moveStart))"
                )
#endif
                return false
            }
#if DEBUG
            splitMs = elapsedMs(since: splitStart)
#endif
        }

        // C11H-207: a drag that carried this panel out of the source controller
        // ends there; its drag session swallows the mouse-up that would clear
        // it, and stale state would turn the next drop into it into a no-op.
        sourceWorkspace.bonsplitController.endTabDrag()
#if DEBUG
        let cleanupStart = ProcessInfo.processInfo.systemUptime
#endif
        cleanupEmptySourceWorkspaceAfterSurfaceMove(
            sourceWorkspace: sourceWorkspace,
            sourceManager: source.workspaceManager,
            sourceWindowId: source.windowId
        )
        // C11H-207: the source window is left in the background; make sure its
        // surviving terminals rebind after the split collapse.
        if destinationManager !== source.workspaceManager, !sourceWorkspace.panels.isEmpty {
            sourceWorkspace.reattachTerminalsAfterExternalRemoval()
        }
#if DEBUG
        let cleanupMs = elapsedMs(since: cleanupStart)
        let focusStart = ProcessInfo.processInfo.systemUptime
#endif

        if focus {
            let destinationWindowId = focusWindow ? windowId(for: destinationManager) : nil
            if let destinationWindowId {
                _ = focusMainWindow(windowId: destinationWindowId)
            }
            destinationManager.focusWorkspace(targetWorkspaceId, surfaceId: panelId, suppressFlash: true)
            if let destinationWindowId {
                reassertCrossWindowSurfaceMoveFocusIfNeeded(
                    destinationWindowId: destinationWindowId,
                    sourceWindowId: source.windowId,
                    destinationWorkspaceId: targetWorkspaceId,
                    destinationPanelId: panelId,
                    destinationManager: destinationManager
                )
            }
        }
#if DEBUG
        let focusMs = elapsedMs(since: focusStart)
        dlog(
            "surface.move.end panel=\(panelId.uuidString.prefix(5)) path=crossWorkspace moved=1 " +
            "sourceWs=\(sourceWorkspace.id.uuidString.prefix(5)) destinationWs=\(destinationWorkspace.id.uuidString.prefix(5)) " +
            "targetPane=\(resolvedTargetPane.id.uuidString.prefix(5)) targetIndex=\(targetIndex.map(String.init) ?? "nil") " +
            "split=\(splitLabel) detachMs=\(detachMs) attachMs=\(attachMs) splitMs=\(splitMs) " +
            "cleanupMs=\(cleanupMs) focusMs=\(focusMs) elapsedMs=\(elapsedMs(since: moveStart))"
        )
#endif

        return true
    }

    @discardableResult
    func moveBonsplitTab(
        bonsplitTabId: UUID,
        toWorkspace targetWorkspaceId: UUID,
        targetPane: PaneID? = nil,
        targetIndex: Int? = nil,
        splitTarget: (orientation: SplitOrientation, insertFirst: Bool)? = nil,
        focus: Bool = true,
        focusWindow: Bool = true
    ) -> Bool {
#if DEBUG
        let moveStart = ProcessInfo.processInfo.systemUptime
        func elapsedMs(since start: TimeInterval) -> String {
            let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
            return String(format: "%.2f", ms)
        }
        dlog(
            "surface.moveBonsplit.begin tab=\(bonsplitTabId.uuidString.prefix(5)) targetWs=\(targetWorkspaceId.uuidString.prefix(5)) " +
            "targetPane=\(targetPane?.id.uuidString.prefix(5) ?? "auto") targetIndex=\(targetIndex.map(String.init) ?? "nil")"
        )
#endif
        guard let located = locateBonsplitSurface(bonsplitTabId: bonsplitTabId) else {
#if DEBUG
            dlog(
                "surface.moveBonsplit.fail tab=\(bonsplitTabId.uuidString.prefix(5)) reason=tabNotFound " +
                "targetWs=\(targetWorkspaceId.uuidString.prefix(5)) elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return false
        }
#if DEBUG
        dlog(
            "surface.moveBonsplit.located tab=\(bonsplitTabId.uuidString.prefix(5)) panel=\(located.panelId.uuidString.prefix(5)) " +
            "sourceWs=\(located.workspaceId.uuidString.prefix(5)) sourceWin=\(located.windowId.uuidString.prefix(5))"
        )
#endif
        let moved = moveSurface(
            panelId: located.panelId,
            toWorkspace: targetWorkspaceId,
            targetPane: targetPane,
            targetIndex: targetIndex,
            splitTarget: splitTarget,
            focus: focus,
            focusWindow: focusWindow
        )
#if DEBUG
        dlog(
            "surface.moveBonsplit.end tab=\(bonsplitTabId.uuidString.prefix(5)) panel=\(located.panelId.uuidString.prefix(5)) " +
            "moved=\(moved ? 1 : 0) elapsedMs=\(elapsedMs(since: moveStart))"
        )
#endif
        return moved
    }

    func workspaceManagerFor(windowId: UUID) -> WorkspaceManager? {
        mainWindowContexts.values.first(where: { $0.windowId == windowId })?.workspaceManager
    }

    /// C11-243: the panel the operator is looking at right now, or nil. Being
    /// seen = selected tab of the focused pane, in the selected workspace of the
    /// key main terminal window, while c11 is frontmost and that window is on the
    /// active Space and not fully occluded. Definition and rationale in
    /// `SurfaceSeenClock.swift`. `reindex: false` skips the context re-keying; the
    /// lookup still refreshes `context.window`, which is harmless here.
    func operatorSeenPanelId() -> UUID? {
        operatorSeenPanel()?.surfaceId
    }

    /// The seen panel with its workspace (C11H-330 reads its flag by both).
    func operatorSeenPanel() -> (workspaceId: UUID, surfaceId: UUID)? {
        guard NSApp.isActive,
              let keyWindow = NSApp.keyWindow, keyWindow.isKeyWindow,
              keyWindow.isOnActiveSpace, keyWindow.occlusionState.contains(.visible),
              let context = contextForMainTerminalWindow(keyWindow, reindex: false),
              let workspace = context.workspaceManager.selectedWorkspace,
              let panelId = workspace.focusedPanelId else { return nil }
        return (workspace.id, panelId)
    }

    func windowId(for workspaceManager: WorkspaceManager) -> UUID? {
        mainWindowContexts.values.first(where: { $0.workspaceManager === workspaceManager })?.windowId
    }

    /// c11 (C11H-197): every main window once, with its live NSWindow, for
    /// window geometry and placement (`AppDelegate+WindowPlacement.swift`).
    func mainWindowEntries() -> [(windowId: UUID, window: NSWindow?, workspaceManager: WorkspaceManager)] {
        var seen: Set<UUID> = []
        return mainWindowContexts.values.compactMap { context in
            guard seen.insert(context.windowId).inserted else { return nil }
            return (context.windowId, context.window ?? windowForMainWindowId(context.windowId), context.workspaceManager)
        }
    }

    /// c11 (C11H-197): persist a window name or theme change soon rather than
    /// waiting for another change (the autosave fingerprint omits them).
    func saveSessionAfterWindowAttributeChange() {
        // The debounced, forced layout save: no conversation-store wait on main.
        noteLayoutChanged(source: "window.attributes")
    }

    func mainWindow(for windowId: UUID) -> NSWindow? {
        windowForMainWindowId(windowId)
    }

    func mainWindowContainingWorkspace(_ workspaceId: UUID) -> NSWindow? {
        for context in mainWindowContexts.values where context.workspaceManager.workspaces.contains(where: { $0.id == workspaceId }) {
            if let window = context.window ?? windowForMainWindowId(context.windowId) {
                return window
            }
        }
        return nil
    }

    func scriptableMainWindows() -> [ScriptableMainWindowState] {
        var results: [ScriptableMainWindowState] = []
        var seen: Set<UUID> = []

        for window in NSApp.orderedWindows {
            guard let context = contextForMainTerminalWindow(window, reindex: false) else { continue }
            guard seen.insert(context.windowId).inserted else { continue }
            results.append(
                ScriptableMainWindowState(
                    windowId: context.windowId,
                    workspaceManager: context.workspaceManager,
                    window: context.window ?? windowForMainWindowId(context.windowId)
                )
            )
        }

        let remaining = mainWindowContexts.values
            .sorted { $0.windowId.uuidString < $1.windowId.uuidString }
            .filter { seen.insert($0.windowId).inserted }

        for context in remaining {
            results.append(
                ScriptableMainWindowState(
                    windowId: context.windowId,
                    workspaceManager: context.workspaceManager,
                    window: context.window ?? windowForMainWindowId(context.windowId)
                )
            )
        }

        return results
    }

    func scriptableMainWindow(windowId: UUID) -> ScriptableMainWindowState? {
        guard let context = mainWindowContexts.values.first(where: { $0.windowId == windowId }) else {
            return nil
        }
        return ScriptableMainWindowState(
            windowId: context.windowId,
            workspaceManager: context.workspaceManager,
            window: context.window ?? windowForMainWindowId(context.windowId)
        )
    }

    func scriptableMainWindowForTab(_ workspaceId: UUID) -> ScriptableMainWindowState? {
        guard let context = contextContainingWorkspaceId(workspaceId) else { return nil }
        return ScriptableMainWindowState(
            windowId: context.windowId,
            workspaceManager: context.workspaceManager,
            window: context.window ?? windowForMainWindowId(context.windowId)
        )
    }

    @discardableResult
    func focusScriptableMainWindow(windowId: UUID, bringToFront shouldBringToFront: Bool) -> Bool {
        guard let state = scriptableMainWindow(windowId: windowId),
              let window = state.window else {
            return false
        }
        setActiveMainWindow(window)
        if shouldBringToFront {
            bringToFront(window)
        }
        return true
    }

    @discardableResult
    func addWorkspace(windowId: UUID, workingDirectory: String? = nil, bringToFront shouldBringToFront: Bool = false) -> UUID? {
        guard let state = scriptableMainWindow(windowId: windowId) else { return nil }
        if shouldBringToFront, let window = state.window {
            setActiveMainWindow(window)
            bringToFront(window)
        }
        let workspace = state.workspaceManager.addWorkspace(
            workingDirectory: workingDirectory,
            select: shouldBringToFront
        )
        return workspace.id
    }

    private func markCommandPaletteOpenRequested(for window: NSWindow?) {
        guard let window,
              let windowId = mainWindowId(for: window) else { return }
        commandPalettePendingOpenByWindowId[windowId] = true
        commandPaletteRecentRequestAtByWindowId[windowId] = ProcessInfo.processInfo.systemUptime
    }

    private func postCommandPaletteRequest(
        name: Notification.Name,
        preferredWindow: NSWindow?,
        source: String,
        markPending: Bool
    ) {
        let targetWindow = preferredWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        if markPending {
            markCommandPaletteOpenRequested(for: targetWindow)
        }
        NotificationCenter.default.post(name: name, object: targetWindow)
#if DEBUG
        dlog(
            "shortcut.palette.request source=\(source) " +
            "target={\(debugWindowToken(targetWindow))} " +
            "pendingMarked=\(markPending ? 1 : 0)"
        )
#endif
    }

    func requestCommandPaletteCommands(preferredWindow: NSWindow? = nil, source: String = "api.commandPalette") {
        postCommandPaletteRequest(
            name: .commandPaletteRequested,
            preferredWindow: preferredWindow,
            source: source,
            markPending: true
        )
    }

    func requestCommandPaletteSwitcher(preferredWindow: NSWindow? = nil, source: String = "api.commandPaletteSwitcher") {
        postCommandPaletteRequest(
            name: .commandPaletteSwitcherRequested,
            preferredWindow: preferredWindow,
            source: source,
            markPending: true
        )
    }

    func requestCommandPaletteRenamePanel(preferredWindow: NSWindow? = nil, source: String = "api.commandPaletteRenameTab") {
        postCommandPaletteRequest(
            name: .commandPaletteRenamePanelRequested,
            preferredWindow: preferredWindow,
            source: source,
            markPending: true
        )
    }

    func requestCommandPaletteRenameWorkspace(
        preferredWindow: NSWindow? = nil,
        source: String = "api.commandPaletteRenameWorkspace"
    ) {
        postCommandPaletteRequest(
            name: .commandPaletteRenameWorkspaceRequested,
            preferredWindow: preferredWindow,
            source: source,
            markPending: true
        )
    }

    /// C11-181: open the tier-1 agent launch picker for the active workspace's
    /// focused pane (⌘⇧A / menu path). The picker anchors at the window's
    /// top-trailing corner when there's no click location.
    func presentAgentPickerForActiveWorkspace() {
        let preferredWindow = [NSApp.keyWindow, NSApp.mainWindow]
            .compactMap { $0 }
            .first(where: { isMainTerminalWindow($0) })
        guard let manager = synchronizeActiveMainWindowContext(preferredWindow: preferredWindow),
              let workspace = manager.selectedWorkspace,
              let pane = workspace.bonsplitController.focusedPaneId else { return }

        let managerWindow = mainWindowContexts.values
            .first(where: { $0.workspaceManager === manager })
            .flatMap { $0.window ?? windowForMainWindowId($0.windowId) }
        guard let window = preferredWindow ?? managerWindow else { return }
        workspace.presentAgentPicker(inPane: pane, window: window, anchoringTo: nil)
    }

    /// The New Agent shortcut: launch the default agent in the active
    /// workspace's focused pane, exactly as a plain left-click on that pane's
    /// A button does. A declined launch opens the picker with the reason, the
    /// same fallback the button takes. Resolves its target like
    /// `presentAgentPickerForActiveWorkspace`, preferring the key event's own
    /// window when the shortcut matcher passes one.
    func launchDefaultAgentForActiveWorkspace(preferredWindow requestedWindow: NSWindow? = nil) {
        let preferredWindow = [requestedWindow, NSApp.keyWindow, NSApp.mainWindow]
            .compactMap { $0 }
            .first(where: { isMainTerminalWindow($0) })
        guard let manager = synchronizeActiveMainWindowContext(preferredWindow: preferredWindow),
              let workspace = manager.selectedWorkspace,
              let pane = workspace.bonsplitController.focusedPaneId else { return }

        let managerWindow = mainWindowContexts.values
            .first(where: { $0.workspaceManager === manager })
            .flatMap { $0.window ?? windowForMainWindowId($0.windowId) }
        let window = preferredWindow ?? managerWindow
#if DEBUG
        if let debugNewAgentLaunchHandler {
            debugNewAgentLaunchHandler(workspace, pane, window)
            return
        }
#endif
        workspace.launchDefaultAgentFromPanelBar(inPane: pane, window: window)
    }

    private func clearCommandPalettePendingOpen(for window: NSWindow?) {
        guard let window,
              let windowId = mainWindowId(for: window) else { return }
        commandPalettePendingOpenByWindowId.removeValue(forKey: windowId)
        commandPaletteRecentRequestAtByWindowId.removeValue(forKey: windowId)
    }

    private func pruneExpiredCommandPalettePendingOpenStates(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        for windowId in Array(commandPalettePendingOpenByWindowId.keys) {
            guard commandPalettePendingOpenByWindowId[windowId] == true else { continue }
            guard let requestedAt = commandPaletteRecentRequestAtByWindowId[windowId] else {
                commandPalettePendingOpenByWindowId.removeValue(forKey: windowId)
#if DEBUG
                dlog("shortcut.palette.pendingPrune windowId=\(windowId.uuidString.prefix(8)) reason=missingTimestamp")
#endif
                continue
            }
            let age = now - requestedAt
            guard age > Self.commandPalettePendingOpenMaxAge else { continue }
            commandPalettePendingOpenByWindowId.removeValue(forKey: windowId)
            commandPaletteRecentRequestAtByWindowId.removeValue(forKey: windowId)
#if DEBUG
            dlog(
                "shortcut.palette.pendingPrune windowId=\(windowId.uuidString.prefix(8)) " +
                "reason=stale ageMs=\(Int(age * 1000))"
            )
#endif
        }
    }

    private func isCommandPalettePendingOpen(for window: NSWindow) -> Bool {
        guard let windowId = mainWindowId(for: window) else { return false }
        pruneExpiredCommandPalettePendingOpenStates()
        return commandPalettePendingOpenByWindowId[windowId] == true
    }

    private func beginCommandPaletteEscapeSuppression(for window: NSWindow?) {
        guard let window,
              let windowId = mainWindowId(for: window) else { return }
        commandPaletteEscapeSuppressionByWindowId.insert(windowId)
        commandPaletteEscapeSuppressionStartedAtByWindowId[windowId] = ProcessInfo.processInfo.systemUptime
    }

    private func endCommandPaletteEscapeSuppression(for window: NSWindow?) {
        guard let window,
              let windowId = mainWindowId(for: window) else { return }
        commandPaletteEscapeSuppressionByWindowId.remove(windowId)
        commandPaletteEscapeSuppressionStartedAtByWindowId.removeValue(forKey: windowId)
    }

    private func shouldConsumeSuppressedEscape(event: NSEvent, window: NSWindow?) -> Bool {
        guard let window,
              let windowId = mainWindowId(for: window),
              commandPaletteEscapeSuppressionByWindowId.contains(windowId) else {
            return false
        }
        if event.isARepeat {
            return true
        }
        let startedAt = commandPaletteEscapeSuppressionStartedAtByWindowId[windowId] ?? 0
        if ProcessInfo.processInfo.systemUptime - startedAt <= 0.35 {
            return true
        }
        // Fallback cleanup when keyUp is lost for any reason.
        endCommandPaletteEscapeSuppression(for: window)
        return false
    }

    private func recentCommandPaletteRequestAge(for window: NSWindow?) -> TimeInterval? {
        guard let window,
              let windowId = mainWindowId(for: window) else {
            return nil
        }
        let now = ProcessInfo.processInfo.systemUptime
        pruneExpiredCommandPalettePendingOpenStates(now: now)
        guard commandPalettePendingOpenByWindowId[windowId] == true else {
            commandPaletteRecentRequestAtByWindowId.removeValue(forKey: windowId)
            return nil
        }
        guard let startedAt = commandPaletteRecentRequestAtByWindowId[windowId] else {
            commandPalettePendingOpenByWindowId.removeValue(forKey: windowId)
            return nil
        }
        let age = now - startedAt
        if age <= Self.commandPaletteRequestGraceInterval {
            return age
        }
        return nil
    }

    private func escapeSuppressionWindow(for event: NSEvent) -> NSWindow? {
        commandPaletteWindowForShortcutEvent(event) ?? event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
    }

    @discardableResult
    private func clearEscapeSuppressionForKeyUp(event: NSEvent, consumeIfSuppressed: Bool = false) -> Bool {
        guard event.type == .keyUp, event.keyCode == 53 else { return false }
        let suppressionWindow = escapeSuppressionWindow(for: event)
        let didConsume = consumeIfSuppressed && shouldConsumeSuppressedEscape(event: event, window: suppressionWindow)
        if let window = suppressionWindow {
            endCommandPaletteEscapeSuppression(for: window)
#if DEBUG
            dlog(
                "shortcut.escape suppressionClear target={\(debugWindowToken(window))} " +
                "keyUpConsumed=\(didConsume ? 1 : 0)"
            )
#endif
            return didConsume
        }
        commandPaletteEscapeSuppressionByWindowId.removeAll()
        commandPaletteEscapeSuppressionStartedAtByWindowId.removeAll()
#if DEBUG
        dlog("shortcut.escape suppressionClear target={nil} clearedAll=1 keyUpConsumed=\(didConsume ? 1 : 0)")
#endif
        return didConsume
    }

    func setCommandPaletteVisible(_ visible: Bool, for window: NSWindow) {
        guard let windowId = mainWindowId(for: window) else { return }
        let wasVisible = commandPaletteVisibilityByWindowId[windowId] ?? false
        commandPaletteVisibilityByWindowId[windowId] = visible
        // Opening (false -> true) always resolves pending-open.
        // Closing (true -> false) also clears stale pending state.
        // Ignore repeated false updates so a stale sync cannot erase an in-flight open request.
        if visible || wasVisible {
            commandPalettePendingOpenByWindowId.removeValue(forKey: windowId)
            commandPaletteRecentRequestAtByWindowId.removeValue(forKey: windowId)
        }
#if DEBUG
        if !visible,
           !wasVisible,
           commandPalettePendingOpenByWindowId[windowId] == true {
            dlog(
                "palette.visibility.retainPending " +
                "window={\(debugWindowToken(window))} visible=0 wasVisible=0 pending=1"
            )
        }
#endif
    }

    func isCommandPaletteVisible(windowId: UUID) -> Bool {
        commandPaletteVisibilityByWindowId[windowId] ?? false
    }

    func setCommandPaletteSelectionIndex(_ index: Int, for window: NSWindow) {
        guard let windowId = mainWindowId(for: window) else { return }
        commandPaletteSelectionByWindowId[windowId] = max(0, index)
    }

    func commandPaletteSelectionIndex(windowId: UUID) -> Int {
        commandPaletteSelectionByWindowId[windowId] ?? 0
    }

    func setCommandPaletteSnapshot(_ snapshot: CommandPaletteDebugSnapshot, for window: NSWindow) {
        guard let windowId = mainWindowId(for: window) else { return }
        commandPaletteSnapshotByWindowId[windowId] = snapshot
    }

    func commandPaletteSnapshot(windowId: UUID) -> CommandPaletteDebugSnapshot {
        commandPaletteSnapshotByWindowId[windowId] ?? .empty
    }

    func isCommandPaletteVisible(for window: NSWindow) -> Bool {
        guard let windowId = mainWindowId(for: window) else { return false }
        return commandPaletteVisibilityByWindowId[windowId] ?? false
    }

    func shouldBlockFirstResponderChangeWhileCommandPaletteVisible(
        window: NSWindow,
        responder: NSResponder?
    ) -> Bool {
        guard isCommandPaletteVisible(for: window) else { return false }
        guard let responder else { return false }
        guard !isCommandPaletteResponder(responder) else { return false }
        return isFocusStealingResponderWhileCommandPaletteVisible(responder)
    }

    private func isCommandPaletteResponder(_ responder: NSResponder) -> Bool {
        if let textView = responder as? NSTextView, textView.isFieldEditor {
            if let delegateView = textView.delegate as? NSView {
                return isInsideCommandPaletteOverlay(delegateView)
            }
            // SwiftUI can attach a non-view delegate to TextField editors.
            // When command palette is visible, its search/rename editor is the
            // only expected field editor inside the main window.
            return true
        }
        if let view = responder as? NSView {
            return isInsideCommandPaletteOverlay(view)
        }
        return false
    }

    private func isFocusStealingResponderWhileCommandPaletteVisible(_ responder: NSResponder) -> Bool {
        if responder is GhosttyNSView || responder is WKWebView {
            return true
        }

        if let textView = responder as? NSTextView,
           !textView.isFieldEditor,
           let delegateView = textView.delegate as? NSView {
            return isTerminalOrBrowserView(delegateView)
        }

        if let view = responder as? NSView {
            return isTerminalOrBrowserView(view)
        }

        return false
    }

    private func isTerminalOrBrowserView(_ view: NSView) -> Bool {
        if view is GhosttyNSView || view is WKWebView {
            return true
        }
        var current: NSView? = view.superview
        while let candidate = current {
            if candidate is GhosttyNSView || candidate is WKWebView {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    private func isInsideCommandPaletteOverlay(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if candidate.identifier == commandPaletteOverlayContainerIdentifier {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    /// Every workspace in every main window, in window order.
    func allMainWindowWorkspaces() -> [Workspace] {
        mainWindowContexts.values.flatMap { $0.workspaceManager.workspaces }
    }

    /// Fleet reads every registered window, without resolving/focusing NSWindows
    /// or rebuilding the scriptable window index.
    /// Each workspace once, even when several context keys share one manager,
    /// so a captain holder is never counted twice (tree, fleet, mail, sidebar).
    func fleetWorkspaces() -> [(windowId: UUID, workspace: Workspace)] {
        fleetWorkspaceManagers().flatMap { windowId, manager in
            manager.workspaces.map { (windowId, $0) }
        }
    }

    /// Each window's manager once, even when contexts share one.
    func fleetWorkspaceManagers() -> [(windowId: UUID, manager: WorkspaceManager)] {
        var seen = Set<ObjectIdentifier>()
        return mainWindowContexts.values.compactMap { context in
            seen.insert(ObjectIdentifier(context.workspaceManager)).inserted
                ? (context.windowId, context.workspaceManager) : nil
        }
    }

    /// Workspace groups are window-local; this lists every window's.
    func fleetWorkspaceGroups() -> [(windowId: UUID, group: WorkspaceGroup)] {
        fleetWorkspaceManagers().flatMap { windowId, manager in
            manager.workspaceGroups.map { (windowId, $0) }
        }
    }

    func locateSurface(surfaceId: UUID) -> (windowId: UUID, workspaceId: UUID, workspaceManager: WorkspaceManager)? {
        for ctx in mainWindowContexts.values {
            for ws in ctx.workspaceManager.workspaces {
                if ws.panels[surfaceId] != nil {
                    return (ctx.windowId, ws.id, ctx.workspaceManager)
                }
            }
        }
        return nil
    }

    /// Resolve the workspace that owns the pane with the given ID. Used by
    /// commands like `markdown.open --pane P` to route independent of
    /// workspace_id so stale env-injected IDs don't misroute the request.
    func locatePane(paneId: UUID) -> (workspace: Workspace, workspaceManager: WorkspaceManager)? {
        for ctx in mainWindowContexts.values {
            for ws in ctx.workspaceManager.workspaces
            where ws.bonsplitController.allPaneIds.contains(where: { $0.id == paneId }) {
                return (ws, ctx.workspaceManager)
            }
        }
        return nil
    }

    /// Resolve the workspace that currently owns a panel/surface ID.
    /// Prefer the provided workspace when available, then fall back to global lookup.
    func workspaceContainingPanel(
        panelId: UUID,
        preferredWorkspaceId: UUID? = nil
    ) -> (workspace: Workspace, workspaceManager: WorkspaceManager)? {
        if let preferredWorkspaceId,
           let manager = workspaceManagerFor(workspaceId: preferredWorkspaceId),
           let workspace = manager.workspaces.first(where: { $0.id == preferredWorkspaceId }),
           workspace.panels[panelId] != nil {
            return (workspace, manager)
        }

        if let located = locateSurface(surfaceId: panelId),
           let workspace = located.workspaceManager.workspaces.first(where: { $0.id == located.workspaceId }),
           workspace.panels[panelId] != nil {
            return (workspace, located.workspaceManager)
        }

        if let preferredWorkspaceId,
           let manager = workspaceManagerFor(workspaceId: preferredWorkspaceId) ?? workspaceManager,
           let workspace = manager.workspaces.first(where: { $0.id == preferredWorkspaceId }),
           workspace.panels[panelId] != nil {
            return (workspace, manager)
        }

        if let manager = workspaceManager,
           let workspace = manager.workspaces.first(where: { $0.panels[panelId] != nil }) {
            return (workspace, manager)
        }

        return nil
    }

    func locateGhosttySurface(_ surface: ghostty_surface_t?) -> (windowId: UUID, workspaceId: UUID, panelId: UUID, workspaceManager: WorkspaceManager)? {
        guard let surface else { return nil }
        for ctx in mainWindowContexts.values {
            for ws in ctx.workspaceManager.workspaces {
                for (panelId, panel) in ws.panels {
                    guard let terminal = panel as? TerminalPanel else { continue }
                    if terminal.surface.surface == surface {
                        return (ctx.windowId, ws.id, panelId, ctx.workspaceManager)
                    }
                }
            }
        }
        return nil
    }

    func refreshTerminalSurfacesAfterGhosttyConfigReload(source: String) {
        var refreshedCount = 0
        forEachTerminalPanel { terminalPanel in
            terminalPanel.hostedView.reconcileGeometryNow()
            terminalPanel.surface.forceRefresh(reason: "appDelegate.refreshAfterGhosttyConfigReload")
            refreshedCount += 1
        }
#if DEBUG
        dlog("reload.config.surfaceRefresh source=\(source) count=\(refreshedCount)")
#endif
    }

    private func forEachTerminalPanel(_ body: (TerminalPanel) -> Void) {
        var seenManagers: Set<ObjectIdentifier> = []

        func visitManager(_ manager: WorkspaceManager?) {
            guard let manager else { return }
            let managerId = ObjectIdentifier(manager)
            guard seenManagers.insert(managerId).inserted else { return }
            for workspace in manager.workspaces {
                for panel in workspace.panels.values {
                    guard let terminalPanel = panel as? TerminalPanel else { continue }
                    body(terminalPanel)
                }
            }
        }

        visitManager(workspaceManager)
        for context in mainWindowContexts.values {
            visitManager(context.workspaceManager)
        }
    }

    func focusMainWindow(windowId: UUID) -> Bool {
        guard let window = windowForMainWindowId(windowId) else { return false }
        if TerminalController.shouldSuppressSocketCommandActivation() {
            // A socket scope may route work here, but never reveals this window.
            return true
        }
        bringToFront(window)
        return true
    }

    enum MainWindowCloseResult {
        case closed
        case notFound
        case invalidState
    }

    /// Explicit socket frame mutation requires AppKit's main thread, but no focus change.
    func resizeMainWindow(windowId: UUID, width: CGFloat?, height: CGFloat?) -> Result<(frame: CGRect, screenDisplayID: UInt32?, screenFrame: CGRect?, screenVisibleFrame: CGRect?, clamped: Bool, changed: Bool), WindowResizePlan.Failure> {
        guard let window = windowForMainWindowId(windowId) else { return .failure(.notFound) }
        guard !window.styleMask.contains(.fullScreen) else { return .failure(.fullscreen) }
        let oldFrame = window.frame
        // Use and report the same actual owning screen for this request, even
        // if the resulting frame later spans a neighboring display.
        let owningScreen = window.screen
        let plan = WindowResizePlan.decide(frame: oldFrame, width: width, height: height,
                                           minSize: window.minSize, visibleFrame: owningScreen?.visibleFrame)
        if plan.write {
            window.setFrame(plan.frame, display: true, animate: false)
        }
        // Report the actual AppKit result, including any native constraints.
        let applied = window.frame
        let clamped = plan.clamped || (width.map { $0 != applied.width } ?? false)
            || (height.map { $0 != applied.height } ?? false)
        let screenDisplayID: UInt32?
        if let screenNumber = owningScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            screenDisplayID = screenNumber.uint32Value
        } else {
            screenDisplayID = nil
        }
        return .success((frame: applied, screenDisplayID: screenDisplayID,
                         screenFrame: owningScreen?.frame,
                         screenVisibleFrame: owningScreen?.visibleFrame,
                         clamped: clamped, changed: applied != oldFrame))
    }

    /// Socket `window.close`: an agent asked for this exact window, so no prompt.
    func closeMainWindow(windowId: UUID) -> MainWindowCloseResult {
        guard let window = windowForMainWindowId(windowId) else { return .notFound }
        guard window.attachedSheet == nil else { return .invalidState }
        closeMainWindowWithoutPrompt(window)
        return .closed
    }

    // MARK: - Main window close guard

    /// Main windows c11 is closing on purpose: a workspace close that already
    /// confirmed (or had nothing to confirm), a shell exiting in the last
    /// pane, an agent's socket or AppleScript close, or a confirmed prompt.
    private var mainWindowsClosingWithoutPrompt: Set<ObjectIdentifier> = []

    /// Wraps each main window's delegate so `windowShouldClose` can ask
    /// first. That covers every `performClose`: the red close button, File >
    /// Close All, and any other caller. The close button is also routed
    /// straight to `closeWindowWithConfirmation` in case AppKit or SwiftUI
    /// swaps the delegate later. Closes c11 means to make pass through
    /// `closeMainWindowWithoutPrompt`.
    private var mainWindowCloseGuards: [ObjectIdentifier: MainWindowCloseGuardDelegate] = [:]

    private func installMainWindowCloseGuard(on window: NSWindow) {
        if let closeButton = window.standardWindowButton(.closeButton) {
            closeButton.target = self
            closeButton.action = #selector(mainWindowCloseButtonPressed(_:))
        }
        let key = ObjectIdentifier(window)
        if let existing = mainWindowCloseGuards[key], window.delegate === existing { return }
        let closeGuard = MainWindowCloseGuardDelegate(forwardingTo: window.delegate, owner: self)
        mainWindowCloseGuards[key] = closeGuard
        window.delegate = closeGuard
    }

    fileprivate func mainWindowShouldClose(_ window: NSWindow) -> Bool {
        if isTerminatingApp || mainWindowsClosingWithoutPrompt.contains(ObjectIdentifier(window)) {
            return true
        }
        closeWindowWithConfirmation(window)
        return false
    }

    fileprivate func mainWindowCloseGuardDidClose(_ window: NSWindow) {
        mainWindowCloseGuards.removeValue(forKey: ObjectIdentifier(window))
    }

#if DEBUG
    func debugHasMainWindowCloseGuard(for window: NSWindow) -> Bool {
        mainWindowCloseGuards[ObjectIdentifier(window)] != nil
    }

    func debugUnregisterMainWindow(_ window: NSWindow) {
        unregisterMainWindow(window)
    }
#endif

    @objc private func mainWindowCloseButtonPressed(_ sender: NSButton) {
        guard let window = sender.window else { return }
        if isTerminatingApp || mainWindowsClosingWithoutPrompt.contains(ObjectIdentifier(window)) {
            window.close()
            return
        }
        closeWindowWithConfirmation(window)
    }

    func closeMainWindowWithoutPrompt(_ window: NSWindow) {
        let key = ObjectIdentifier(window)
        mainWindowsClosingWithoutPrompt.insert(key)
        defer { mainWindowsClosingWithoutPrompt.remove(key) }
        window.performClose(nil)
    }

    /// Asks before closing a main window. Cancel is the first button, so
    /// Return and Escape keep the window; closing takes a click. Presented as
    /// a sheet so nothing on this path can block the main thread.
    private func confirmCloseMainWindow(_ window: NSWindow, onConfirm: @escaping () -> Void) {
#if DEBUG
        if let debugCloseMainWindowConfirmationHandler {
            if debugCloseMainWindowConfirmationHandler(window) { onConfirm() }
            return
        }
#endif
        guard window.attachedSheet == nil else {
            NSSound.beep()
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "dialog.closeWindow.title", defaultValue: "Close window?")
        // C11H-24: a window holding hc terminals says its close ends them.
        let windowEndsSession = mainWindowContexts[ObjectIdentifier(window)]?.workspaceManager.workspaces.contains {
            $0.closeEndsHCSession(panelIds: Array($0.panels.keys))
        } ?? false
        alert.informativeText = HCCloseCopy.groupMessage(
            String(
                localized: "dialog.closeWindow.message",
                defaultValue: "This will close the current window and all of its workspaces."
            ),
            endsSession: windowEndsSession
        )
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        alert.addButton(withTitle: windowEndsSession
            ? HCCloseCopy.groupConfirmLabel
            : String(localized: "common.close", defaultValue: "Close"))
            .hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            // Close after the sheet has detached; performClose refuses a window
            // that still has a sheet attached.
            DispatchQueue.main.async { onConfirm() }
        }
    }

    @discardableResult
    func closeWindowWithConfirmation(_ window: NSWindow) -> Bool {
        guard isMainTerminalWindow(window) else {
            window.performClose(nil)
            return true
        }
        confirmCloseMainWindow(window) { [weak self, weak window] in
            guard let self, let window else { return }
            self.closeMainWindowWithoutPrompt(window)
        }
        return true
    }

    private func orderedMainWindowSummaries(referenceWindowId: UUID?) -> [MainWindowSummary] {
        let summaries = listMainWindowSummaries()
        return summaries.sorted { lhs, rhs in
            let lhsIsReference = lhs.windowId == referenceWindowId
            let rhsIsReference = rhs.windowId == referenceWindowId
            if lhsIsReference != rhsIsReference { return lhsIsReference }
            if lhs.isKeyWindow != rhs.isKeyWindow { return lhs.isKeyWindow }
            if lhs.isVisible != rhs.isVisible { return lhs.isVisible }
            return lhs.windowId.uuidString < rhs.windowId.uuidString
        }
    }

    private func windowLabelsById(orderedSummaries: [MainWindowSummary], referenceWindowId: UUID?) -> [UUID: String] {
        var labels: [UUID: String] = [:]
        for (index, summary) in orderedSummaries.enumerated() {
            if summary.windowId == referenceWindowId {
                labels[summary.windowId] = String(localized: "menu.currentWindow", defaultValue: "Current Window")
            } else {
                // c11 (C11H-197): a named window is labelled by its name.
                labels[summary.windowId] = menuLabel(forWindowId: summary.windowId, fallbackNumber: index + 1)
            }
        }
        return labels
    }

    private func workspaceDisplayName(_ workspace: Workspace) -> String {
        let trimmed = workspace.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "workspace.displayName.fallback", defaultValue: "Workspace") : trimmed
    }

    private func rollbackDetachedSurface(
        _ detached: Workspace.DetachedPanelTransfer,
        to workspace: Workspace,
        sourcePane: PaneID?,
        sourceIndex: Int?,
        focus: Bool
    ) {
        let rollbackPane = sourcePane.flatMap { pane in
            workspace.bonsplitController.allPaneIds.first(where: { $0 == pane })
        } ?? workspace.bonsplitController.focusedPaneId
            ?? workspace.bonsplitController.allPaneIds.first
        guard let rollbackPane else { return }
        _ = workspace.attachDetachedPanel(
            detached,
            inPane: rollbackPane,
            atIndex: sourceIndex,
            focus: focus
        )
    }

    private func cleanupEmptySourceWorkspaceAfterSurfaceMove(
        sourceWorkspace: Workspace,
        sourceManager: WorkspaceManager,
        sourceWindowId: UUID
    ) {
        guard sourceWorkspace.panels.isEmpty else { return }
        guard sourceManager.workspaces.contains(where: { $0.id == sourceWorkspace.id }) else { return }

        if sourceManager.workspaces.count > 1 {
            sourceManager.closeWorkspace(sourceWorkspace)
        } else {
            // C11H-207: a drag into another window runs this inside that
            // window's drop, while the source window still owns the drag
            // session. Close it on the next turn, if it is still empty.
            DispatchQueue.main.async { [weak self, weak sourceWorkspace, weak sourceManager] in
                guard let self, let sourceWorkspace, let sourceManager,
                      sourceWorkspace.panels.isEmpty,
                      sourceManager.workspaces.count == 1,
                      sourceManager.workspaces.first?.id == sourceWorkspace.id else { return }
                _ = self.closeMainWindow(windowId: sourceWindowId)
            }
        }
    }

    private func reassertCrossWindowSurfaceMoveFocusIfNeeded(
        destinationWindowId: UUID,
        sourceWindowId: UUID,
        destinationWorkspaceId: UUID,
        destinationPanelId: UUID,
        destinationManager: WorkspaceManager
    ) {
        let reassert: () -> Void = { [weak self, weak destinationManager] in
            guard let self, let destinationManager else { return }
            guard let workspace = destinationManager.workspaces.first(where: { $0.id == destinationWorkspaceId }),
                  workspace.panels[destinationPanelId] != nil else {
                return
            }
            guard let destinationWindow = self.mainWindow(for: destinationWindowId) else { return }
            guard let keyWindow = NSApp.keyWindow,
                  let keyWindowId = self.mainWindowId(for: keyWindow),
                  keyWindowId == sourceWindowId,
                  keyWindow !== destinationWindow else {
                return
            }

            self.bringToFront(destinationWindow)
            destinationManager.focusWorkspace(
                destinationWorkspaceId,
                surfaceId: destinationPanelId,
                suppressFlash: true
            )
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: reassert)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: reassert)
    }

    private func windowForMainWindowId(_ windowId: UUID) -> NSWindow? {
        if let ctx = mainWindowContexts.values.first(where: { $0.windowId == windowId }),
           let window = ctx.window {
            return window
        }
        let expectedIdentifier = "cmux.main.\(windowId.uuidString)"
        return NSApp.windows.first(where: { $0.identifier?.rawValue == expectedIdentifier })
    }

    /// C11H-138: the main window that shows `manager`, for anchoring a picker.
    func mainWindow(for manager: WorkspaceManager) -> NSWindow? {
        mainWindowContexts.values.first { $0.workspaceManager === manager }.flatMap { resolvedWindow(for: $0) }
    }

    private func resolvedWindow(for context: MainWindowContext) -> NSWindow? {
        guard let window = context.window ?? windowForMainWindowId(context.windowId) else {
            return nil
        }
        context.window = window
        return window
    }

    private func mainWindowId(from window: NSWindow) -> UUID? {
        guard let raw = window.identifier?.rawValue else { return nil }
        let prefix = "cmux.main."
        guard raw.hasPrefix(prefix) else { return nil }
        let suffix = String(raw.dropFirst(prefix.count))
        return UUID(uuidString: suffix)
    }

    private func reindexMainWindowContextIfNeeded(_ context: MainWindowContext, for window: NSWindow) {
        let desiredKey = ObjectIdentifier(window)
        if mainWindowContexts[desiredKey] === context {
            context.window = window
            return
        }

        let contextKeys = mainWindowContexts.compactMap { key, value in
            value === context ? key : nil
        }
        for key in contextKeys {
            mainWindowContexts.removeValue(forKey: key)
        }

        if let conflicting = mainWindowContexts[desiredKey], conflicting !== context {
            context.window = window
            return
        }

        mainWindowContexts[desiredKey] = context
        context.window = window
        notifyMainWindowContextsDidChange()
    }

    private func contextForMainTerminalWindow(_ window: NSWindow, reindex: Bool = true) -> MainWindowContext? {
        guard isMainTerminalWindow(window) else { return nil }

        if let context = mainWindowContexts[ObjectIdentifier(window)] {
            context.window = window
            return context
        }

        if let windowId = mainWindowId(from: window),
           let context = mainWindowContexts.values.first(where: { $0.windowId == windowId }) {
            if reindex {
                reindexMainWindowContextIfNeeded(context, for: window)
            } else {
                context.window = window
            }
            return context
        }

        let windowNumber = window.windowNumber
        if windowNumber >= 0,
           let context = mainWindowContexts.values.first(where: { candidate in
               let candidateWindow = candidate.window ?? windowForMainWindowId(candidate.windowId)
               return candidateWindow?.windowNumber == windowNumber
           }) {
            if reindex {
                reindexMainWindowContextIfNeeded(context, for: window)
            } else {
                context.window = window
            }
            return context
        }

        return nil
    }

    private func unregisterMainWindowContext(for window: NSWindow) -> MainWindowContext? {
        guard let removed = contextForMainTerminalWindow(window, reindex: false) else { return nil }
        let removedKeys = mainWindowContexts.compactMap { key, value in
            value === removed ? key : nil
        }
        for key in removedKeys {
            mainWindowContexts.removeValue(forKey: key)
        }
        notifyMainWindowContextsDidChange()
        return removed
    }

    private func discardOrphanedMainWindowContext(_ context: MainWindowContext) {
        let contextKeys = mainWindowContexts.compactMap { key, value in
            value === context ? key : nil
        }
        for key in contextKeys {
            mainWindowContexts.removeValue(forKey: key)
        }
        notifyMainWindowContextsDidChange()

        commandPaletteVisibilityByWindowId.removeValue(forKey: context.windowId)
        commandPalettePendingOpenByWindowId.removeValue(forKey: context.windowId)
        commandPaletteRecentRequestAtByWindowId.removeValue(forKey: context.windowId)
        commandPaletteEscapeSuppressionByWindowId.remove(context.windowId)
        commandPaletteEscapeSuppressionStartedAtByWindowId.removeValue(forKey: context.windowId)
        commandPaletteSelectionByWindowId.removeValue(forKey: context.windowId)
        commandPaletteSnapshotByWindowId.removeValue(forKey: context.windowId)

        if workspaceManager === context.workspaceManager {
            if let nextContext = mainWindowContexts.values.first(where: { resolvedWindow(for: $0) != nil }) {
                workspaceManager = nextContext.workspaceManager
                sidebarState = nextContext.sidebarState
                sidebarSelectionState = nextContext.sidebarSelectionState
                TerminalController.shared.setActiveWorkspaceManager(nextContext.workspaceManager)
            } else {
                workspaceManager = nil
                sidebarState = nil
                sidebarSelectionState = nil
                TerminalController.shared.setActiveWorkspaceManager(nil)
            }
        }

        HCHeldEndNotices.shared.capture()
        if let store = notificationStore {
            for workspace in context.workspaceManager.workspaces {
                store.clearNotifications(forWorkspaceId: workspace.id)
            }
        }
        // C11H-417: a held end's notice moves to a window that remains, or waits for one.
        DispatchQueue.main.async { MainActor.assumeIsolated { HCHeldEndNotices.shared.reassert() } }
    }

    /// Workspace routing can skip a context whose window has already gone
    /// away, leaving its manager retained indefinitely. Prune those entries
    /// before choosing a live context so every workspace-creation route also
    /// repairs stale registrations.
    private func pruneOrphanedMainWindowContexts() {
        var seen = Set<ObjectIdentifier>()
        let contexts = Array(mainWindowContexts.values)
        for context in contexts where seen.insert(ObjectIdentifier(context)).inserted {
            guard resolvedWindow(for: context) == nil else { continue }
            discardOrphanedMainWindowContext(context)
        }
    }

    // c11 (C11H-197): internal, for views hosted outside the window's SwiftUI
    // root (the title bar accessory) and the window geometry monitor.
    func mainWindowId(for window: NSWindow) -> UUID? {
        if let context = mainWindowContexts[ObjectIdentifier(window)] {
            return context.windowId
        }
        guard let rawIdentifier = window.identifier?.rawValue,
              rawIdentifier.hasPrefix("cmux.main.") else { return nil }
        let idPart = String(rawIdentifier.dropFirst("cmux.main.".count))
        return UUID(uuidString: idPart)
    }

    private func commandPaletteOverlayContainer(in window: NSWindow) -> NSView? {
        guard let searchRoot = window.contentView?.superview ?? window.contentView else { return nil }
        var stack: [NSView] = [searchRoot]
        while let candidate = stack.popLast() {
            if candidate.identifier == commandPaletteOverlayContainerIdentifier {
                return candidate
            }
            stack.append(contentsOf: candidate.subviews)
        }
        return nil
    }

    private func isCommandPaletteOverlayPresented(in window: NSWindow) -> Bool {
        guard let container = commandPaletteOverlayContainer(in: window) else { return false }
        return !container.isHidden && container.alphaValue > 0.001
    }

    private func isCommandPaletteResponderActive(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if let textView = responder as? NSTextView,
           textView.isFieldEditor,
           !(textView.delegate is NSView) {
            // Field-editor delegates can be non-view responders. Confirm the overlay is
            // mounted and visible to avoid treating unrelated editors as palette input.
            return isCommandPaletteOverlayPresented(in: window)
        }
        return isCommandPaletteResponder(responder)
    }

    private func commandPaletteMarkedTextInput(in window: NSWindow) -> NSTextView? {
        if let textView = window.firstResponder as? NSTextView,
           isCommandPaletteResponder(textView),
           textView.hasMarkedText() {
            return textView
        }

        if let textField = window.firstResponder as? NSTextField,
           let editor = textField.currentEditor() as? NSTextView,
           isCommandPaletteResponder(editor),
           editor.hasMarkedText() {
            return editor
        }

        return nil
    }

    private func isCommandPaletteEffectivelyVisible(in window: NSWindow) -> Bool {
        isCommandPaletteVisible(for: window)
            || isCommandPalettePendingOpen(for: window)
            || isCommandPaletteOverlayPresented(in: window)
            || isCommandPaletteResponderActive(in: window)
    }

    private func activeCommandPaletteWindow() -> NSWindow? {
        pruneExpiredCommandPalettePendingOpenStates()
        if let keyWindow = NSApp.keyWindow,
           isMainTerminalWindow(keyWindow),
           isCommandPaletteEffectivelyVisible(in: keyWindow) {
            return keyWindow
        }
        if let mainWindow = NSApp.mainWindow,
           isMainTerminalWindow(mainWindow),
           isCommandPaletteEffectivelyVisible(in: mainWindow) {
            return mainWindow
        }
        if let orderedWindow = NSApp.orderedWindows.first(where: { window in
            isMainTerminalWindow(window) && isCommandPaletteEffectivelyVisible(in: window)
        }) {
            return orderedWindow
        }
        if let visibleWindowId = commandPaletteVisibilityByWindowId.first(where: { $0.value })?.key {
            return windowForMainWindowId(visibleWindowId)
        }
        if let pendingWindowId = commandPalettePendingOpenByWindowId.first(where: { $0.value })?.key {
            return windowForMainWindowId(pendingWindowId)
        }
        return nil
    }

    private func commandPaletteWindowForShortcutEvent(_ event: NSEvent) -> NSWindow? {
        if let scopedWindow = mainWindowForShortcutEvent(event) {
            return scopedWindow
        }
        return activeCommandPaletteWindow()
    }

    private func contextForMainWindow(_ window: NSWindow?) -> MainWindowContext? {
        guard let window, isMainTerminalWindow(window) else { return nil }
        return mainWindowContexts[ObjectIdentifier(window)]
    }

#if DEBUG
    private func debugManagerToken(_ manager: WorkspaceManager?) -> String {
        guard let manager else { return "nil" }
        return String(describing: Unmanaged.passUnretained(manager).toOpaque())
    }

    private func debugWindowToken(_ window: NSWindow?) -> String {
        guard let window else { return "nil" }
        let id = mainWindowId(for: window).map { String($0.uuidString.prefix(8)) } ?? "none"
        let ident = window.identifier?.rawValue ?? "nil"
        let shortIdent: String
        if ident.count > 120 {
            shortIdent = String(ident.prefix(120)) + "..."
        } else {
            shortIdent = ident
        }
        return "num=\(window.windowNumber) id=\(id) ident=\(shortIdent) key=\(window.isKeyWindow ? 1 : 0) main=\(window.isMainWindow ? 1 : 0)"
    }

    private func debugContextToken(_ context: MainWindowContext?) -> String {
        guard let context else { return "nil" }
        let selected = context.workspaceManager.selectedWorkspaceId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        let hasWindow = (context.window != nil || windowForMainWindowId(context.windowId) != nil) ? 1 : 0
        return "id=\(String(context.windowId.uuidString.prefix(8))) mgr=\(debugManagerToken(context.workspaceManager)) tabs=\(context.workspaceManager.workspaces.count) selected=\(selected) hasWindow=\(hasWindow)"
    }

    private func debugShortcutRouteSnapshot(event: NSEvent? = nil) -> String {
        let activeManager = workspaceManager
        let activeWindowId = activeManager.flatMap { windowId(for: $0) }.map { String($0.uuidString.prefix(8)) } ?? "nil"
        let selectedWorkspace = activeManager?.selectedWorkspaceId.map { String($0.uuidString.prefix(5)) } ?? "nil"

        let contexts = mainWindowContexts.values
            .map { context in
                let marker = (activeManager != nil && context.workspaceManager === activeManager) ? "*" : "-"
                let window = context.window ?? windowForMainWindowId(context.windowId)
                let selected = context.workspaceManager.selectedWorkspaceId.map { String($0.uuidString.prefix(5)) } ?? "nil"
                return "\(marker)\(String(context.windowId.uuidString.prefix(8))){mgr=\(debugManagerToken(context.workspaceManager)),win=\(window?.windowNumber ?? -1),key=\((window?.isKeyWindow ?? false) ? 1 : 0),main=\((window?.isMainWindow ?? false) ? 1 : 0),tabs=\(context.workspaceManager.workspaces.count),selected=\(selected)}"
            }
            .sorted()
            .joined(separator: ",")

        let eventWindowNumber = event.map { String($0.windowNumber) } ?? "nil"
        let eventWindow = event?.window
        return "eventWinNum=\(eventWindowNumber) eventWin={\(debugWindowToken(eventWindow))} keyWin={\(debugWindowToken(NSApp.keyWindow))} mainWin={\(debugWindowToken(NSApp.mainWindow))} activeMgr=\(debugManagerToken(activeManager)) activeWinId=\(activeWindowId) activeSelected=\(selectedWorkspace) contexts=[\(contexts)]"
    }
#endif

    private func mainWindowForShortcutEvent(_ event: NSEvent) -> NSWindow? {
        if let window = event.window, isMainTerminalWindow(window) {
            return window
        }
        let eventWindowNumber = event.windowNumber
        if eventWindowNumber > 0,
           let numberedWindow = NSApp.window(withWindowNumber: eventWindowNumber),
           isMainTerminalWindow(numberedWindow) {
            return numberedWindow
        }
        if let keyWindow = NSApp.keyWindow, isMainTerminalWindow(keyWindow) {
            return keyWindow
        }
        if let mainWindow = NSApp.mainWindow, isMainTerminalWindow(mainWindow) {
            return mainWindow
        }
        return nil
    }

    fileprivate func workspaceManagerForShortcutEvent(_ event: NSEvent) -> WorkspaceManager? {
        mainWindowForShortcutEvent(event).flatMap { contextForMainWindow($0)?.workspaceManager } ?? workspaceManager
    }

    /// Re-sync app-level active window pointers from the currently focused main terminal window.
    /// This keeps menu/shortcut actions window-scoped even if the cached `tabManager` drifts.
    @discardableResult
    func synchronizeActiveMainWindowContext(preferredWindow: NSWindow? = nil) -> WorkspaceManager? {
        let (context, source): (MainWindowContext?, String) = {
            if let preferredWindow,
               let context = contextForMainWindow(preferredWindow) {
                return (context, "preferredWindow")
            }
            if let context = contextForMainWindow(NSApp.keyWindow) {
                return (context, "keyWindow")
            }
            if let context = contextForMainWindow(NSApp.mainWindow) {
                return (context, "mainWindow")
            }
            if let activeManager = workspaceManager,
               let activeContext = mainWindowContexts.values.first(where: { $0.workspaceManager === activeManager }) {
                return (activeContext, "activeManager")
            }
            return (mainWindowContexts.values.first, "firstContextFallback")
        }()

#if DEBUG
        let beforeManagerToken = debugManagerToken(workspaceManager)
        dlog(
            "shortcut.sync.pre source=\(source) preferred={\(debugWindowToken(preferredWindow))} chosen={\(debugContextToken(context))} \(debugShortcutRouteSnapshot())"
        )
#endif
        guard let context else { return workspaceManager }
        let alreadyActive =
            workspaceManager === context.workspaceManager
            && sidebarState === context.sidebarState
            && sidebarSelectionState === context.sidebarSelectionState
        if alreadyActive {
#if DEBUG
            dlog(
                "shortcut.sync.post source=\(source) beforeMgr=\(beforeManagerToken) afterMgr=\(debugManagerToken(workspaceManager)) chosen={\(debugContextToken(context))} nochange=1 \(debugShortcutRouteSnapshot())"
            )
#endif
            return context.workspaceManager
        }
        if let window = context.window ?? windowForMainWindowId(context.windowId) {
            setActiveMainWindow(window)
        } else {
            workspaceManager = context.workspaceManager
            sidebarState = context.sidebarState
            sidebarSelectionState = context.sidebarSelectionState
            TerminalController.shared.setActiveWorkspaceManager(context.workspaceManager)
        }
#if DEBUG
        dlog(
            "shortcut.sync.post source=\(source) beforeMgr=\(beforeManagerToken) afterMgr=\(debugManagerToken(workspaceManager)) chosen={\(debugContextToken(context))} \(debugShortcutRouteSnapshot())"
        )
#endif
        return context.workspaceManager
    }

    private struct FocusedTerminalShortcutContext {
        let workspaceManager: WorkspaceManager
        let workspaceId: UUID
        let panelId: UUID
    }

    private func resolveShortcutWorkspaceManager(for workspaceId: UUID, preferredWindow: NSWindow? = nil) -> WorkspaceManager? {
        if let manager = workspaceManagerFor(workspaceId: workspaceId) {
            return manager
        }
        if let preferredWindow,
           let context = contextForMainWindow(preferredWindow),
           context.workspaceManager.workspaces.contains(where: { $0.id == workspaceId }) {
            return context.workspaceManager
        }
        if let activeManager = workspaceManager,
           activeManager.workspaces.contains(where: { $0.id == workspaceId }) {
            return activeManager
        }
        return nil
    }

    private func focusedTerminalShortcutContext(preferredWindow: NSWindow? = nil) -> FocusedTerminalShortcutContext? {
        let targetWindow = preferredWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        let responder = targetWindow?.firstResponder
            ?? NSApp.keyWindow?.firstResponder
            ?? NSApp.mainWindow?.firstResponder
        guard let ghosttyView = cmuxOwningGhosttyView(for: responder),
              let workspaceId = ghosttyView.workspaceId,
              let panelId = ghosttyView.terminalSurface?.id,
              let manager = resolveShortcutWorkspaceManager(for: workspaceId, preferredWindow: targetWindow) else {
            return nil
        }
        return FocusedTerminalShortcutContext(
            workspaceManager: manager,
            workspaceId: workspaceId,
            panelId: panelId
        )
    }

    private func preferredMainWindowContextForShortcuts(event: NSEvent) -> MainWindowContext? {
        if let context = contextForMainWindow(event.window) {
            return context
        }
        if let context = contextForMainWindow(NSApp.keyWindow) {
            return context
        }
        if let context = contextForMainWindow(NSApp.mainWindow) {
            return context
        }
        if let activeManager = workspaceManager,
           let activeContext = mainWindowContexts.values.first(where: { $0.workspaceManager === activeManager }) {
            return activeContext
        }
        return mainWindowContexts.values.first
    }

    private func activateMainWindowContextForShortcutEvent(_ event: NSEvent) {
        let preferredWindow = mainWindowForShortcutEvent(event)
#if DEBUG
        dlog(
            "shortcut.activate.pre event=\(NSWindow.keyDescription(event)) preferred={\(debugWindowToken(preferredWindow))} \(debugShortcutRouteSnapshot(event: event))"
        )
#endif
        _ = synchronizeActiveMainWindowContext(preferredWindow: preferredWindow)
#if DEBUG
        dlog(
            "shortcut.activate.post event=\(NSWindow.keyDescription(event)) preferred={\(debugWindowToken(preferredWindow))} \(debugShortcutRouteSnapshot(event: event))"
        )
#endif
    }

    @discardableResult
    func toggleSidebarInActiveMainWindow() -> Bool {
        if let activeManager = workspaceManager,
           let activeContext = mainWindowContexts.values.first(where: { $0.workspaceManager === activeManager }) {
            if let window = activeContext.window ?? windowForMainWindowId(activeContext.windowId) {
                setActiveMainWindow(window)
            }
            activeContext.sidebarState.toggle()
            return true
        }
        if let keyContext = contextForMainWindow(NSApp.keyWindow) {
            if let window = keyContext.window ?? windowForMainWindowId(keyContext.windowId) {
                setActiveMainWindow(window)
            }
            keyContext.sidebarState.toggle()
            return true
        }
        if let mainContext = contextForMainWindow(NSApp.mainWindow) {
            if let window = mainContext.window ?? windowForMainWindowId(mainContext.windowId) {
                setActiveMainWindow(window)
            }
            mainContext.sidebarState.toggle()
            return true
        }
        if let fallbackContext = mainWindowContexts.values.first {
            if let window = fallbackContext.window ?? windowForMainWindowId(fallbackContext.windowId) {
                setActiveMainWindow(window)
            }
            fallbackContext.sidebarState.toggle()
            return true
        }
        if let sidebarState {
            sidebarState.toggle()
            return true
        }
        return false
    }

    func sidebarState(for window: NSWindow?) -> SidebarState? {
        contextForMainWindow(window)?.sidebarState
    }

    /// Content width of the window that owns this sidebar state; 0 when unknown,
    /// which `SidebarLayoutPolicy.effectiveWidth` treats as a wide window.
    func sidebarWindowContentWidth(for state: SidebarState) -> Double {
        guard let context = mainWindowContexts.values.first(where: { $0.sidebarState === state }),
              let window = context.window ?? windowForMainWindowId(context.windowId) else { return 0 }
        return Double(window.contentView?.bounds.width ?? window.contentLayoutRect.width)
    }

    /// Exact window geometry snapshot; callers must already be on main.
    func sidebarLayout(for manager: WorkspaceManager) -> [String: Any]? {
        guard let context = mainWindowContexts.values.first(where: { $0.workspaceManager === manager }),
              let window = context.window ?? windowForMainWindowId(context.windowId) else { return nil }
        let state = context.sidebarState
        let width = SidebarLayoutPolicy.effectiveWidth(Double(state.persistedWidth),
            windowWidth: Double(window.contentView?.bounds.width ?? window.contentLayoutRect.width))
        let scale = ChromeScaleTokens.resolved().multiplier
        let tiles = SidebarLayoutPolicy.showsTiles(width: width, scale: Double(scale))
        return ["window_id": context.windowId.uuidString, "double_wide": tiles,
                "requested_width": Double(state.persistedWidth), "effective_width": width,
                "columns": tiles ? SidebarLayoutPolicy.columns(width: width, scale: Double(scale)) : 1,
                "density": state.shownDensity.rawValue]
    }

    func sidebarVisibility(windowId: UUID) -> Bool? {
        mainWindowContexts.values.first(where: { $0.windowId == windowId })?.sidebarState.isVisible
    }

    @objc func openNewMainWindow(_ sender: Any?) {
        PanelLineage.shared.withOrigin(.operator) { _ = createMainWindow() }
    }

    @objc func openWindow(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        openFromServicePasteboard(pasteboard, target: .window, error: error)
    }

    @objc func openTab(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        openFromServicePasteboard(pasteboard, target: .workspace, error: error)
    }

    private enum ServiceOpenTarget {
        case window
        case workspace
    }

    private func openFromServicePasteboard(
        _ pasteboard: NSPasteboard,
        target: ServiceOpenTarget,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        let pathURLs = FinderServicePathResolver.servicePathURLs(from: pasteboard)
        guard !pathURLs.isEmpty else {
            error.pointee = Self.serviceErrorNoPath
            return
        }

        let directories = externalOpenDirectories(from: pathURLs)
        guard !directories.isEmpty else {
            error.pointee = Self.serviceErrorNoPath
            return
        }

        prepareForExplicitOpenIntentAtStartup()
        for directory in directories {
            switch target {
            case .window:
                _ = createMainWindow(initialWorkingDirectory: directory)
            case .workspace:
                openWorkspaceFromService(workingDirectory: directory)
            }
        }
    }

    private func openWorkspaceFromService(workingDirectory: String) {
        openWorkspaceForExternalDirectory(
            workingDirectory: workingDirectory,
            debugSource: "service.openTab"
        )
    }

    private func prepareForExplicitOpenIntentAtStartup() {
        didHandleExplicitOpenIntentAtStartup = true
        if !didAttemptStartupSessionRestore {
            startupSessionSnapshot = nil
            didAttemptStartupSessionRestore = true
            finishInitialSessionReadiness()
        }
    }

    private func externalOpenDirectories(from urls: [URL]) -> [String] {
        FinderServicePathResolver.orderedUniqueDirectories(from: urls)
    }

    private func openWorkspaceForExternalDirectory(
        workingDirectory: String,
        debugSource: String
    ) {
        if addWorkspaceInPreferredMainWindow(
            workingDirectory: workingDirectory,
            shouldBringToFront: true,
            debugSource: debugSource
        ) != nil {
            return
        }
        _ = createMainWindow(initialWorkingDirectory: workingDirectory)
    }

    @discardableResult
    func addWorkspaceInPreferredMainWindow(
        workingDirectory: String? = nil,
        shouldBringToFront: Bool = false,
        event: NSEvent? = nil,
        debugSource: String = "unspecified"
    ) -> UUID? {
        #if DEBUG
        logWorkspaceCreationRouting(
            phase: "request",
            source: debugSource,
            reason: "add_workspace",
            event: event,
            chosenContext: nil,
            workingDirectory: workingDirectory
        )
        #endif
        guard let context = preferredMainWindowContextForWorkspaceCreation(event: event, debugSource: debugSource) else {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "no_context",
                source: debugSource,
                reason: "context_selection_failed",
                event: event,
                chosenContext: nil,
                workingDirectory: workingDirectory
            )
            #endif
            return nil
        }
        guard let window = resolvedWindow(for: context) else {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "no_context",
                source: debugSource,
                reason: "context_window_missing",
                event: event,
                chosenContext: context,
                workingDirectory: workingDirectory
            )
            #endif
            discardOrphanedMainWindowContext(context)
            return nil
        }
        setActiveMainWindow(window)
        if shouldBringToFront {
            bringToFront(window)
        }

        let workspace: Workspace
        if let workingDirectory {
            workspace = context.workspaceManager.addWorkspace(workingDirectory: workingDirectory, select: true)
        } else {
            workspace = context.workspaceManager.addTab(select: true)
        }
        #if DEBUG
        logWorkspaceCreationRouting(
            phase: "created",
            source: debugSource,
            reason: "workspace_created",
            event: event,
            chosenContext: context,
            workspaceId: workspace.id,
            workingDirectory: workingDirectory
        )
        #endif
        return workspace.id
    }

    /// Materializes a workspace from a `WorkspaceApplyPlan` chosen via the
    /// New Workspace dialog. Injects the dialog's working directory and
    /// (optionally) the configured agent's launch command on the first
    /// terminal surface that has none, then runs the plan through
    /// `WorkspaceLayoutExecutor`.
    @MainActor
    @discardableResult
    func applyWorkspacePlanInPreferredMainWindow(
        plan: WorkspaceApplyPlan,
        workingDirectory: String,
        workspaceName: String? = nil,
        launchAgent: Bool,
        debugSource: String = "createWorkspaceSheet",
        activate: Bool = true
    ) -> UUID? {
        guard let context = preferredMainWindowContextForWorkspaceCreation(debugSource: debugSource) else {
            return nil
        }
        guard let window = resolvedWindow(for: context) else {
            discardOrphanedMainWindowContext(context)
            return nil
        }
        // Socket callers pass `activate: false` unless the command is allowed
        // to move focus.
        if activate {
            setActiveMainWindow(window)
            bringToFront(window)
        }

        var configuredLaunch: (surfaceId: String, agent: AgentType, launch: ResolvedAgentLaunch)?
        var injected = plan
        injected.workspace.workingDirectory = workingDirectory
        if let trimmed = workspaceName?.trimmingCharacters(in: .whitespaces), !trimmed.isEmpty {
            injected.workspace.title = trimmed
        }
        if launchAgent {
            let userDefault = DefaultAgentConfigStore.shared.current
            let projectConfig = DefaultAgentProjectConfig.find(from: workingDirectory)
            let resolved = DefaultAgentResolver.resolve(
                explicitAgent: nil,
                userDefault: userDefault,
                projectConfig: projectConfig
            )
            let command = resolved.launch.command
            if let idx = injected.surfaces.firstIndex(where: { surface in
                surface.kind == .terminal && (surface.command?.isEmpty ?? true)
            }) {
                // Submit after layout materialization so prompt ownership can
                // bind to the actual terminal object, without filesystem I/O here.
                configuredLaunch = (injected.surfaces[idx].id, resolved.agent, resolved.launch)
                injected.surfaces[idx].command = nil
                // No orientation prompt is baked by default (see
                // `c11OrientPrompt`), so mirror launchAgentSurface: stamp the
                // identity the sidebar would otherwise wait on the agent to
                // report — a placeholder title and the pinned model (the type
                // comes from AgentDetector). Only fill fields the spec left
                // unset so an explicit blueprint always wins.
                if injected.surfaces[idx].title == nil {
                    injected.surfaces[idx].title = String(
                        localized: "agent.launch.placeholderTitle",
                        defaultValue: "Awaiting first task"
                    )
                }
                let cfg = DefaultAgentResolver.agentConfig(for: resolved.agent, userDefault: userDefault, projectConfig: projectConfig)
                let model = cfg.model.trimmingCharacters(in: .whitespacesAndNewlines)
                if !model.isEmpty {
                    var meta = injected.surfaces[idx].metadata ?? [:]
                    if meta[MetadataKey.model] == nil {
                        meta[MetadataKey.model] = .string(model)
                        injected.surfaces[idx].metadata = meta
                    }
                }
                // C11-178 rail-1: record the blueprint launch, but only when a
                // real command resolved — matches site 1's
                // `guard !command.isEmpty` contract so an empty-resolvable agent
                // (which injects a bare "\n") never logs a phantom launch.
                if !command.isEmpty, let store = AgentLaunchStatsStore.shared {
                    let stats = ResolvedLaunch(harness: resolved.agent.rawValue, model: cfg.model, effort: cfg.effort)
                    DispatchQueue.global(qos: .utility).async { store.recordLaunch(stats, source: .blueprint) }
                }
            }
        }

        let dependencies = WorkspaceLayoutExecutorDependencies(
            workspaceManager: context.workspaceManager,
            workspaceRefMinter: { uuid in "workspace:\(uuid.uuidString)" },
            surfaceRefMinter: { uuid in "panel:\(uuid.uuidString)" },
            paneRefMinter: { uuid in "area:\(uuid.uuidString)" }
        )
        let result = WorkspaceLayoutExecutor.apply(
            injected,
            options: ApplyOptions(select: activate),
            dependencies: dependencies
        )
        if let configuredLaunch,
           let ref = result.surfaceRefs[configuredLaunch.surfaceId],
           let panelId = UUID(uuidString: ref.replacingOccurrences(of: "panel:", with: "")),
           let workspace = context.workspaceManager.workspaces.first(where: { $0.terminalPanel(for: panelId) != nil }),
           let panel = workspace.terminalPanel(for: panelId) {
            let missionRoot = workspace.missionRoot
            panel.submitConfiguredAgentLaunch(agent: configuredLaunch.agent, launch: configuredLaunch.launch, missionRoot: missionRoot) { [weak workspace, weak panel] in
                guard let workspace, let panel else { return false }
                return workspace.terminalPanel(for: panel.id) === panel && workspace.missionRoot == missionRoot
            }
        }
        #if DEBUG
        for failure in result.failures {
            FocusLogStore.shared.append(
                "createWorkspace.apply failure code=\(failure.code) step=\(failure.step) message=\(failure.message)"
            )
        }
        #endif

        guard !result.workspaceRef.isEmpty else { return nil }
        CreateWorkspaceRecents.record(workingDirectory)
        let prefix = "workspace:"
        let uuidPart = result.workspaceRef.hasPrefix(prefix)
            ? String(result.workspaceRef.dropFirst(prefix.count))
            : result.workspaceRef
        return UUID(uuidString: uuidPart)
    }

    /// Returns the working directory of the workspace currently selected in
    /// the window that would host a new workspace. Used to pre-fill the
    /// New Workspace dialog. Returns `nil` if no main window is available
    /// or the focused workspace has no recorded cwd.
    @MainActor
    /// The directory the New Workspace sheet starts from: the selected
    /// workspace's root, so a drifted shell never seeds the next workspace's
    /// root (C11-238), else its focused cwd.
    func focusedWorkspaceWorkingDirectory() -> String? {
        guard let context = preferredMainWindowContextForWorkspaceCreation(debugSource: "createWorkspaceSheet.cwd") else {
            return nil
        }
        guard let selectedId = context.workspaceManager.selectedWorkspaceId,
              let workspace = context.workspaceManager.workspaces.first(where: { $0.id == selectedId }) else {
            return nil
        }
        if let root = Workspace.usableRootDirectory(workspace.rootDirectory) {
            return root
        }
        let dir = workspace.currentDirectory
        return dir.isEmpty ? nil : dir
    }

    private func preferredMainWindowContextForWorkspaceCreation(
        event: NSEvent? = nil,
        debugSource: String = "unspecified"
    ) -> MainWindowContext? {
        pruneOrphanedMainWindowContexts()

        if let context = mainWindowContext(forShortcutEvent: event, debugSource: debugSource) {
            return context
        }

        // If a keyboard event identifies a specific window but that context
        // can't be resolved, do not fall back to another window.
        if shortcutEventHasAddressableWindow(event) {
#if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "event_context_required_no_fallback",
                event: event,
                chosenContext: nil
            )
#endif
            return nil
        }

        if let keyWindow = NSApp.keyWindow,
           let context = contextForMainTerminalWindow(keyWindow) {
#if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "key_window",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        if let mainWindow = NSApp.mainWindow,
           let context = contextForMainTerminalWindow(mainWindow) {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "main_window",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        for window in NSApp.orderedWindows where isMainTerminalWindow(window) {
            if let context = contextForMainTerminalWindow(window) {
                #if DEBUG
                logWorkspaceCreationRouting(
                    phase: "choose",
                    source: debugSource,
                    reason: "ordered_windows",
                    event: event,
                    chosenContext: context
                )
                #endif
                return context
            }
        }

        let fallback = mainWindowContexts.values.first(where: { resolvedWindow(for: $0) != nil })
        #if DEBUG
        logWorkspaceCreationRouting(
            phase: "choose",
            source: debugSource,
            reason: "fallback_first_context",
            event: event,
            chosenContext: fallback
        )
#endif
        return fallback
    }

    private func shortcutEventHasAddressableWindow(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        // NSEvent.windowNumber can be 0 for responder-chain events that are not
        // actually bound to an NSWindow (notably some WebKit key paths).
        return event.window != nil || event.windowNumber > 0
    }

    private func mainWindowContext(
        forShortcutEvent event: NSEvent?,
        debugSource: String = "unspecified"
    ) -> MainWindowContext? {
        guard let event else { return nil }

        if let eventWindow = event.window,
           let context = contextForMainTerminalWindow(eventWindow) {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "event_window",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        if event.windowNumber > 0,
           let numberedWindow = NSApp.window(withWindowNumber: event.windowNumber),
           let context = contextForMainTerminalWindow(numberedWindow) {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "event_window_number",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        if event.windowNumber > 0,
           let context = mainWindowContexts.values.first(where: { candidate in
               let window = candidate.window ?? windowForMainWindowId(candidate.windowId)
               return window?.windowNumber == event.windowNumber
           }) {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "event_window_number_scan",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        #if DEBUG
        logWorkspaceCreationRouting(
            phase: "choose",
            source: debugSource,
            reason: "event_context_not_found",
            event: event,
            chosenContext: nil
        )
        #endif
        return nil
    }

    private func preferredMainWindowContextForShortcutRouting(event: NSEvent) -> MainWindowContext? {
        if let context = mainWindowContext(forShortcutEvent: event, debugSource: "shortcut.routing") {
            return context
        }

        if shortcutEventHasAddressableWindow(event) {
#if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: "shortcut.routing",
                reason: "event_context_required_no_fallback",
                event: event,
                chosenContext: nil
            )
#endif
            return nil
        }

        if let keyWindow = NSApp.keyWindow,
           let context = contextForMainTerminalWindow(keyWindow) {
            return context
        }

        if let mainWindow = NSApp.mainWindow,
           let context = contextForMainTerminalWindow(mainWindow) {
            return context
        }

        if let activeManager = workspaceManager,
           let context = mainWindowContexts.values.first(where: { $0.workspaceManager === activeManager }) {
            return context
        }

        return mainWindowContexts.values.first
    }

    @discardableResult
    private func synchronizeShortcutRoutingContext(event: NSEvent) -> Bool {
        guard let context = preferredMainWindowContextForShortcutRouting(event: event) else {
#if DEBUG
            FocusLogStore.shared.append(
                "shortcut.route reason=no_context_no_fallback eventWin=\(event.windowNumber) keyCode=\(event.keyCode)"
            )
#endif
            return false
        }

        let alreadyActive =
            workspaceManager === context.workspaceManager
            && sidebarState === context.sidebarState
            && sidebarSelectionState === context.sidebarSelectionState
        if alreadyActive { return true }

        if let window = context.window ?? windowForMainWindowId(context.windowId) {
            setActiveMainWindow(window)
        } else {
            workspaceManager = context.workspaceManager
            sidebarState = context.sidebarState
            sidebarSelectionState = context.sidebarSelectionState
            TerminalController.shared.setActiveWorkspaceManager(context.workspaceManager)
        }

#if DEBUG
        FocusLogStore.shared.append(
            "shortcut.route reason=sync activeTM=\(pointerString(workspaceManager)) chosen={\(summarizeContextForWorkspaceRouting(context))}"
        )
#endif
        return true
    }

    @discardableResult
    func createMainWindow(
        initialWorkingDirectory: String? = nil,
        sessionWindowSnapshot: SessionWindowSnapshot? = nil
    ) -> UUID {
        // c11 (C11H-197): a restored window keeps its saved UUID, name and theme.
        let windowId = restorableWindowId(sessionWindowSnapshot?.windowId) ?? UUID()
        if let sessionWindowSnapshot {
            restoreMainWindowAttributes(windowId: windowId, name: sessionWindowSnapshot.name,
                                        themeName: sessionWindowSnapshot.theme)
        }
        let workspaceManager = WorkspaceManager(initialWorkingDirectory: initialWorkingDirectory)
        if let workspaceManagerSnapshot = sessionWindowSnapshot?.workspaceManager {
            workspaceManager.restoreSessionSnapshot(workspaceManagerSnapshot)
        }

        let sidebarWidth = sessionWindowSnapshot?.sidebar.width
            .map(SessionPersistencePolicy.sanitizedSidebarWidth)
            ?? SessionPersistencePolicy.defaultSidebarWidth
        let sidebarState = SidebarState(
            isVisible: sessionWindowSnapshot?.sidebar.isVisible ?? true,
            persistedWidth: CGFloat(sidebarWidth)
        )
        let sidebarSelectionState = SidebarSelectionState(
            selection: sessionWindowSnapshot?.sidebar.selection.sidebarSelection ?? .tabs
        )
        let notificationStore = TerminalNotificationStore.shared

        let root = ContentView(updateViewModel: updateViewModel, windowId: windowId)
            .environmentObject(workspaceManager)
            .environmentObject(notificationStore)
            .environmentObject(sidebarState)
            .environmentObject(sidebarSelectionState)

        let window = NSWindow(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: CGFloat(SessionPersistencePolicy.defaultWindowWidth),
                height: CGFloat(SessionPersistencePolicy.defaultWindowHeight)
            ),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = WindowAttributesStore.shared.name(for: windowId) ?? ""
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.isMovable = false
        applyMainWindowSizeConstraints(to: window)
        let restoredFrame = resolvedWindowFrame(from: sessionWindowSnapshot)
        if let restoredFrame {
            window.setFrame(restoredFrame, display: false)
        } else if let defaultFrame = Self.firstLaunchPrimaryWindowFrame(
            window: window,
            fallbackDisplay: currentDisplayGeometries().fallback
        ) {
            window.setFrame(defaultFrame, display: false)
        } else {
            window.center()
        }
        window.contentView = MainWindowHostingView(rootView: root)

        // Apply shared window styling.
        attachUpdateAccessory(to: window)
        applyWindowDecorations(to: window)

        // Keep a strong reference so the window isn't deallocated.
        let controller = MainWindowController(window: window)
        controller.onClose = { [weak self, weak controller] in
            guard let self, let controller else { return }
            self.mainWindowControllers.removeAll(where: { $0 === controller })
        }
        window.delegate = controller
        mainWindowControllers.append(controller)

        registerMainWindow(
            window,
            windowId: windowId,
            workspaceManager: workspaceManager,
            sidebarState: sidebarState,
            sidebarSelectionState: sidebarSelectionState
        )
        installFileDropOverlay(on: window, workspaceManager: workspaceManager)
        if TerminalController.shouldSuppressSocketCommandActivation() {
            window.orderFront(nil)
            if TerminalController.socketCommandAllowsInAppFocusMutations() {
                setActiveMainWindow(window)
            }
        } else if staysBehindUntilActivated {
            // C11-724: restored by a restart asked for from behind another app.
            window.orderFront(nil)
            setActiveMainWindow(window)
        } else {
            window.makeKeyAndOrderFront(nil)
            setActiveMainWindow(window)
            NSApp.activate(ignoringOtherApps: true)
        }
        if let restoredFrame {
            window.setFrame(restoredFrame, display: true)
#if DEBUG
            dlog(
                "session.restore.frameApplied window=\(windowId.uuidString.prefix(8)) " +
                    "applied={\(debugNSRectDescription(window.frame))}"
            )
#endif
        }
        return windowId
    }

    func applyMainWindowSizeConstraints(to window: NSWindow) {
        let minContentSize = NSSize(
            width: CGFloat(SessionPersistencePolicy.minimumWindowWidth),
            height: CGFloat(SessionPersistencePolicy.minimumWindowHeight)
        )
        window.contentMinSize = minContentSize
        window.minSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: minContentSize)).size
    }

    @objc func checkForUpdates(_ sender: Any?) {
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? C11Identity.releaseBundleIdentifier
        let feedURL = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
        guard C11Identity.shouldStartSparkleUpdater(
            bundleIdentifier: bundleIdentifier,
            feedURL: feedURL
        ) else { return }
        updateViewModel.overrideState = nil
        updateController.checkForUpdates()
    }

    func openWelcomeWorkspace() {
        guard let context = preferredMainWindowContextForWorkspaceCreation(event: nil, debugSource: "welcome") else {
            return
        }
        if let window = context.window ?? windowForMainWindowId(context.windowId) {
            setActiveMainWindow(window)
            bringToFront(window)
        }
        // Present primer before any shell spawns; workspace is created only
        // in the completion chain so no PTY exists until the user acts.
        if TCCPrimer.shouldPresent() {
            presentTCCPrimer { [weak self] in
                guard let self else { return }
                if AgentSkillsOnboarding.shouldPresent() {
                    self.presentAgentSkillsOnboarding { [weak self] in
                        self?.continueWelcomeWorkspaceSetup(context: context)
                    }
                } else {
                    self.continueWelcomeWorkspaceSetup(context: context)
                }
            }
        } else if AgentSkillsOnboarding.shouldPresent() {
            presentAgentSkillsOnboarding { [weak self] in
                self?.continueWelcomeWorkspaceSetup(context: context)
            }
        } else {
            continueWelcomeWorkspaceSetup(context: context)
        }
    }

    private func continueWelcomeWorkspaceSetup(context: MainWindowContext) {
        guard context.window != nil || windowForMainWindowId(context.windowId) != nil else { return }
        let workspace = context.workspaceManager.addWorkspace(select: true, autoWelcomeIfNeeded: false)
        sendWelcomeCommandWhenReady(to: workspace)
    }

    func sendWelcomeCommandWhenReady(to workspace: Workspace, markShownOnSend: Bool = false) {
        runWhenInitialTerminalReady(in: workspace) { initialPanel in
            if markShownOnSend {
                UserDefaults.standard.set(true, forKey: WelcomeSettings.shownKey)
            }
            WelcomeSettings.performQuadLayout(on: workspace, initialPanel: initialPanel)
        }
    }

    // MARK: - New Workspace sheet

    /// Strong reference for the New Workspace dialog window. Same AppKit
    /// retention gotcha as `agentSkillsOnboardingWindow` — the willClose
    /// observer below clears this on user-initiated close.
    private var createWorkspaceSheetWindow: NSWindow?
    private var createWorkspaceSheetCloseObserver: NSObjectProtocol?

    /// Show the New Workspace dialog. Called from File → New Workspace, the
    /// ⌘N shortcut, and the "+" buttons. If no main window exists yet, falls
    /// back to spawning a new main window — the dialog has nothing to host
    /// the new workspace into otherwise.
    @MainActor
    func presentCreateWorkspaceSheet() {
        // Prune stale registrations even when this request reuses an already
        // open picker and returns before resolving the preferred window.
        pruneOrphanedMainWindowContexts()
        if mainWindowContexts.isEmpty {
            openNewMainWindow(nil)
            return
        }
        if let existing = createWorkspaceSheetWindow {
            if existing.isVisible {
                existing.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                return
            }
            // A close notification can still be queued on the main operation
            // queue after `close()` has removed the window from AppKit.
            // Discard that stale reference so this request can create a new one.
            createWorkspaceSheetWindow = nil
            if let observer = createWorkspaceSheetCloseObserver {
                NotificationCenter.default.removeObserver(observer)
            }
            createWorkspaceSheetCloseObserver = nil
        }
        let initialDirectory = focusedWorkspaceWorkingDirectory()
            ?? FileManager.default.homeDirectoryForCurrentUser.path

        // Capture the operator's current screen before activating the dialog.
        // NSWindow.center() always targets NSScreen.main (the menu-bar screen);
        // on multi-monitor setups that misplaces the dialog off the screen the
        // operator is actually working on. Read this now while the active main
        // window is still key.
        let targetScreen = NSApp.keyWindow?.screen
            ?? NSApp.mainWindow?.screen
            ?? NSScreen.main

        // visibleFrame excludes the menu bar and a visible Dock, so the sheet is
        // sized to what the operator can actually see. The list is always sized
        // against two rows of pins, so adding pins mid-use never outgrows it.
        let visibleHeight = Self.createWorkspaceVisibleHeight(of: targetScreen)
        let sizing = CreateWorkspaceSizing(visibleHeight: visibleHeight)
        #if DEBUG
        dlog(
            "createWorkspace.size visibleHeight=\(Int(visibleHeight)) " +
            "fixed=\(Int(CreateWorkspaceSheetMetrics.fixedHeight(pinRows: CreateWorkspaceSheetMetrics.budgetPinRows))) " +
            "listRows=\(sizing.listRows) scroll=\(sizing.maxContentHeight != nil)"
        )
        #endif
        let rootView = CreateWorkspaceSheet(
            initialDirectory: initialDirectory,
            sizing: sizing,
            openRoots: { [weak self] in self?.openWorkspaceRootDirectories() ?? [] },
            onSwitchToOpen: { [weak self] path in
                guard let self, self.switchToOpenWorkspace(rootDirectory: path) else { return false }
                self.createWorkspaceSheetWindow?.close()
                return true
            },
            onCancel: { [weak self] in self?.createWorkspaceSheetWindow?.close() },
            onCreate: { [weak self] outcome in
                guard let self else { return }
                let originScope = PanelLineage.shared.enterOrigin(.operator)
                defer { PanelLineage.shared.exitOrigin(originScope) }
                _ = self.applyWorkspacePlanInPreferredMainWindow(
                    plan: outcome.plan,
                    workingDirectory: outcome.workingDirectory,
                    workspaceName: outcome.workspaceName,
                    launchAgent: outcome.launchAgent
                )
                self.createWorkspaceSheetWindow?.close()
            }
        )
        // NSHostingController with .preferredContentSize keeps the window's
        // content size synced to SwiftUI's intrinsic size. Plain NSHostingView
        // assigned to contentView leaves the window stuck at its initial
        // contentRect, which on first layout clamps the SwiftUI content to
        // a too-short frame; the dialog only snaps to its real size after a
        // focus-driven relayout. See the new-workspace tiny-dialog regression
        // observed in the 0.47.0 prod build.
        let controller = NSHostingController(rootView: rootView)
        controller.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable]
        window.title = String(
            localized: "createWorkspace.windowTitle",
            defaultValue: "New Workspace"
        )
        window.isReleasedWhenClosed = false
        window.level = .modalPanel
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Defer centering: NSHostingController with .preferredContentSize
        // syncs the window's content size during SwiftUI's first layout pass,
        // so center()'ing before makeKey runs against a smaller-than-final
        // frame and the dialog lands off-center once it grows. Position on
        // the captured screen, with the standard HIG "1/3 from the top"
        // vertical placement.
        DispatchQueue.main.async { [weak window] in
            guard let window, let screen = targetScreen else { return }
            let visible = screen.visibleFrame
            let frame = window.frame
            let x = visible.origin.x + (visible.width - frame.width) / 2
            let preferredTop = visible.origin.y + (visible.height - frame.height) * 2.0 / 3.0 + frame.height
            // Never any part off-screen: clamp the top edge as well as the bottom.
            let y = CreateWorkspaceSheetMetrics.originY(
                desiredTop: preferredTop, height: frame.height, minY: visible.minY, maxY: visible.maxY
            )
            window.setFrameOrigin(NSPoint(x: x, y: y))
        }
        createWorkspaceSheetWindow = window
        pinCreateWorkspaceSheetTopEdge(window, sizing: sizing)
        createWorkspaceSheetCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            guard let self, let window, self.createWorkspaceSheetWindow === window else { return }
            if let observer = self.createWorkspaceSheetCloseObserver {
                NotificationCenter.default.removeObserver(observer)
            }
            self.createWorkspaceSheetCloseObserver = nil
            self.createWorkspaceSheetWindow = nil
        }
    }

    /// `visibleFrame` height of the screen the picker opens on (DEBUG builds can
    /// simulate another with C11_CREATE_WORKSPACE_VISIBLE_HEIGHT).
    private static func createWorkspaceVisibleHeight(of screen: NSScreen?) -> CGFloat {
        var height = screen?.visibleFrame.height ?? 900
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["C11_CREATE_WORKSPACE_VISIBLE_HEIGHT"],
           let simulated = Double(raw), simulated > 300 {
            height = CGFloat(simulated)
        }
        #endif
        return height
    }

    /// The sheet's height changes with the pin rows (none, one, two). Keep its
    /// top edge where it is so the title never jumps, but always inside the
    /// screen's visible frame (top and bottom); a user drag moves the anchor,
    /// and a move to another screen re-sizes the list for that screen.
    private func pinCreateWorkspaceSheetTopEdge(_ window: NSWindow, sizing: CreateWorkspaceSizing) {
        var anchoredTop = window.frame.maxY
        var adjusting = false
        let center = NotificationCenter.default

        func clamp() {
            guard let visible = window.screen?.visibleFrame else { return }
            let frame = window.frame
            let y = CreateWorkspaceSheetMetrics.originY(
                desiredTop: anchoredTop, height: frame.height, minY: visible.minY, maxY: visible.maxY
            )
            guard abs(y - frame.origin.y) > 0.5 else { return }
            adjusting = true
            window.setFrameOrigin(NSPoint(x: frame.origin.x, y: y))
            adjusting = false
            anchoredTop = window.frame.maxY
        }

        let moved = center.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main) { _ in
            if !adjusting { anchoredTop = window.frame.maxY }
        }
        let resized = center.addObserver(forName: NSWindow.didResizeNotification, object: window, queue: .main) { _ in
            let frame = window.frame
            guard abs(frame.maxY - anchoredTop) > 0.5 else { return }
            adjusting = true
            window.setFrameOrigin(NSPoint(x: frame.origin.x, y: anchoredTop - frame.height))
            adjusting = false
            clamp()
        }
        let screenChanged = center.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main) { _ in
            sizing.update(visibleHeight: Self.createWorkspaceVisibleHeight(of: window.screen))
            // The new list size lands on the next layout pass; clamp once now
            // and the resize observer clamps again after it.
            anchoredTop = window.frame.maxY
            clamp()
        }
        // The first placement (centering) runs asynchronously after the window
        // opens; adopt whatever top edge it settles on.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { anchoredTop = window.frame.maxY }
        var closeToken: NSObjectProtocol?
        closeToken = center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            center.removeObserver(moved)
            center.removeObserver(resized)
            center.removeObserver(screenChanged)
            if let closeToken { center.removeObserver(closeToken) }
        }
    }

    /// Standardized root directories of every workspace open in this c11.
    @MainActor
    func openWorkspaceRootDirectories() -> Set<String> {
        var roots = Set<String>()
        for context in mainWindowContexts.values {
            for workspace in context.workspaceManager.workspaces {
                if let root = workspace.rootDirectory, !root.isEmpty {
                    roots.insert(RecentsPath.normalize(root))
                }
            }
        }
        return roots
    }

    /// Select the workspace whose root directory is `rootDirectory` and bring
    /// its window forward. False when none is open.
    @MainActor
    @discardableResult
    func switchToOpenWorkspace(rootDirectory: String) -> Bool {
        let target = RecentsPath.normalize(rootDirectory)
        for context in mainWindowContexts.values {
            guard let workspace = context.workspaceManager.workspaces.first(where: {
                guard let root = $0.rootDirectory else { return false }
                return RecentsPath.normalize(root) == target
            }) else { continue }
            guard let window = context.window
                ?? NSApp.windows.first(where: { $0.identifier?.rawValue == "cmux.main.\(context.windowId.uuidString)" })
            else { continue }
            context.workspaceManager.selectWorkspace(workspace)
            context.workspaceManager.acknowledgeOperatorOpen(workspaceId: workspace.id) // C11H-246: a recents pick
            setActiveMainWindow(window)
            bringToFront(window)
            return true
        }
        return false
    }

    // MARK: - Agent skill onboarding

    /// Strong reference so the NSWindow isn't deallocated while visible. A
    /// weak ref + isReleasedWhenClosed=false is not a replacement — AppKit
    /// retains the window only when it's on-screen as a key/main window, and
    /// can release it across app-activation edges. The `willClose` observer
    /// below nils this out on user-initiated close so we don't leak.
    private var agentSkillsOnboardingWindow: NSWindow?
    private var agentSkillsOnboardingCloseObserver: NSObjectProtocol?

    /// If the user has a detected agent environment missing the current skill
    /// set and hasn't already seen the onboarding sheet, show it over the
    /// frontmost window. Consent-gated; the sheet never writes without an
    /// explicit click.
    /// C11-724: a socket caller that reports an activation (the test hooks
    /// `app.simulate_active`, `simulate_app_active`) never raises the skills
    /// window; it waits for the operator's own next activation.
    static func offersSkillsOnboardingOnActivation(underXCTest: Bool) -> Bool {
        !underXCTest && !TerminalController.shouldSuppressSocketCommandActivation()
    }

    func presentAgentSkillsOnboardingIfNeeded() {
        guard AgentSkillsOnboarding.shouldPresent() else { return }
        presentAgentSkillsOnboarding()
    }

    func presentAgentSkillsOnboarding(onCompletion: (() -> Void)? = nil) {
        if let existing = agentSkillsOnboardingWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        // Initial content height is a starting point only — the
        // preferredContentSize sync below drives the actual window
        // height from SwiftUI's intrinsic layout on first relayout.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = String(localized: "agentSkills.onboarding.windowTitle", defaultValue: "c11 Agent Skills")
        window.isReleasedWhenClosed = false
        window.level = .modalPanel
        let rootView = AgentSkillsOnboardingSheet(onDismiss: { [weak window] in
            window?.close()
        })
        // NSHostingController.sizingOptions = .preferredContentSize syncs
        // the controller's preferredContentSize from SwiftUI's intrinsic
        // layout on every relayout (macOS 13+). AppKit propagates the
        // controller's preferredContentSize to the containing window's
        // contentSize, so the window auto-fits the SwiftUI content height
        // as the install/celebratory states change row counts. Reading
        // `view.fittingSize` immediately after assigning the controller
        // (the previous approach) returned zero because SwiftUI hadn't
        // laid out yet — the window stayed at the pre-set frame and the
        // content compressed onto the same Y.
        let hosting = NSHostingController(rootView: rootView)
        if #available(macOS 13.0, *) {
            hosting.sizingOptions = [.preferredContentSize]
        }
        window.contentViewController = hosting
        window.center()
        window.makeKeyAndOrderFront(nil)
        agentSkillsOnboardingWindow = window
        // Observe willClose so we can drop the strong reference and mark the
        // onboarding sheet as dismissed for the remainder of this launch —
        // covers the close-button path that never runs our SwiftUI onDismiss
        // callbacks and would otherwise let a sibling welcome workspace pop
        // the panel back up in the same run.
        agentSkillsOnboardingCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            AgentSkillsOnboarding.markDismissedThisLaunch()
            DispatchQueue.main.async { C11TipCenter.shared.resume() }
            if let observer = self.agentSkillsOnboardingCloseObserver {
                NotificationCenter.default.removeObserver(observer)
            }
            self.agentSkillsOnboardingCloseObserver = nil
            self.agentSkillsOnboardingWindow = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                onCompletion?()
            }
        }
    }

    // MARK: - What's different in c11 (C11H-127)

    private var whatsDifferentWindow: NSWindow?
    private var whatsDifferentCloseObserver: NSObjectProtocol?
    private var whatsDifferentModel: WhatsDifferentModel?
    private var whatsDifferentReadyObservation: HCObservation?
    private var whatsDifferentAutoPending = false
    /// C11H-267: the variant the pending first-launch presentation shows.
    private var whatsDifferentAutoAudience: WhatsDifferentAudience = .standard
    /// From session readiness until the sheet is up or known not to show.
    private var whatsDifferentDecisionPending = false

    private func finishWhatsDifferentDecision() {
        guard whatsDifferentDecisionPending else { return }
        whatsDifferentDecisionPending = false
        DispatchQueue.main.async { C11TipCenter.shared.resume() }
    }

    /// Shows the sheet once per content version, after the startup graph is
    /// ready so its counts are true. Never under `C11_QA_LAUNCH` or XCTest.
    /// It gates nothing: terminals have already started.
    func presentWhatsDifferentIfNeeded() {
        // C11H-267, C11H-335: a c11 1.x upgrader gets the upgrade note once,
        // an adopted profile the adoption note once; everyone else the
        // standard sheet once per content version.
        let presentation: WhatsDifferent.Presentation = isRunningUnderXCTestCached ? .nothing : WhatsDifferent.autoPresentation(
            qa: QALaunchPolicy.current(), origin: C11UpgradeOrigin.current(),
            upgradeNoteShown: WhatsDifferent.upgradeNoteShown(), adoptNoteShown: WhatsDifferent.adoptNoteShown(),
            shownVersion: WhatsDifferent.shownVersion())
        let audience: WhatsDifferentAudience
        switch presentation {
        case .nothing:
            finishWhatsDifferentDecision()
            return
        case .standard: audience = .standard
        case .upgradeFrom1x: audience = .upgradeFrom1x
        case .adopted: audience = .adopted
        }
        whatsDifferentAutoAudience = audience
        // Wait for hc's first ready inventory, so the machines are known when
        // the picture is drawn and it does not grow a moment later. Never
        // longer than a few seconds: a slow core still gets the sheet.
        guard let session = HCBackendComposition.shared.session else {
            presentWhatsDifferent(takeFocus: false, audience: audience)
            return
        }
        whatsDifferentAutoPending = true
        whatsDifferentReadyObservation = session.observe(on: .main) { [weak self] snapshot in
            guard case .ready = snapshot.readiness else { return }
            MainActor.assumeIsolated { self?.finishWhatsDifferentAutoPresent() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.finishWhatsDifferentAutoPresent()
        }
    }

    private func finishWhatsDifferentAutoPresent() {
        guard whatsDifferentAutoPending else { return }
        whatsDifferentAutoPending = false
        whatsDifferentReadyObservation?.cancel()
        whatsDifferentReadyObservation = nil
        // One more turn, so the machine directory's own observer of the same
        // snapshot has applied it.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.presentWhatsDifferent(takeFocus: false, audience: self.whatsDifferentAutoAudience)
        }
    }

    /// Help > What's New in c11 2.0 (`takeFocus`), and the first-launch path,
    /// which brings the window forward without taking the keyboard from a
    /// terminal the user may already be typing in.
    /// `audience` nil is this profile's own variant (Help menu).
    func presentWhatsDifferent(takeFocus: Bool = true, audience: WhatsDifferentAudience? = nil) {
        let audience = audience ?? WhatsDifferent.audience(origin: C11UpgradeOrigin.current())
        WhatsDifferent.markShown(audience)
        if let existing = whatsDifferentWindow {
            whatsDifferentModel?.refresh()
            whatsDifferentModel?.page = 0
            if takeFocus {
                existing.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            } else {
                existing.orderFront(nil)
            }
            return
        }
        let model = WhatsDifferentModel { [weak self] in self?.whatsDifferentPlaces() ?? [] }
        whatsDifferentModel = model
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: WhatsDifferentSheet.width, height: 560),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = WhatsDifferentSheet.windowTitle(audience)
        window.isReleasedWhenClosed = false
        window.identifier = WhatsDifferentSheet.windowIdentifier
        // Open on the Space the user is on, beside a full-screen window too.
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        // C11H-335: each page's link reuses an operator action: Window ▸ hc
        // Core, and Settings ▸ Herder Topography.
        let hosting = NSHostingController(rootView: WhatsDifferentSheet(
            model: model,
            audience: audience,
            onOpenCore: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let manager = self.synchronizeActiveMainWindowContext() else { return }
                    PanelLineage.shared.withOrigin(.operator) { manager.openCoreUtility() }
                    // The operator clicked: bring the window holding the new
                    // hc Core panel forward, as Window ▸ hc Core does.
                    if let context = self.mainWindowContexts.values.first(where: { $0.workspaceManager === manager }) {
                        (context.window ?? self.windowForMainWindowId(context.windowId))?.makeKeyAndOrderFront(nil)
                    }
                }
            },
            onOpenMachines: { [weak self] in
                MainActor.assumeIsolated {
                    self?.openPreferencesWindow(debugSource: "whatsNew", navigationTarget: .machines)
                }
            },
            onDone: { [weak window] in
                window?.close()
            }))
        if #available(macOS 13.0, *) {
            hosting.sizingOptions = [.preferredContentSize]
        }
        window.contentViewController = hosting
        // Size to the content before placing it, so it is centred as drawn.
        hosting.view.layoutSubtreeIfNeeded()
        let fitting = hosting.view.fittingSize
        if fitting.width > 0, fitting.height > 0 { window.setContentSize(fitting) }
        let parentWindow = (NSApp.keyWindow ?? NSApp.mainWindow)
            ?? mainWindowContexts.values.compactMap(\.window).first { $0.isVisible }
        if let parent = parentWindow, parent.isVisible {
            let frame = parent.frame
            var origin = NSPoint(x: frame.midX - window.frame.width / 2,
                                 y: frame.midY - window.frame.height / 2)
            if let visible = (parent.screen ?? NSScreen.main)?.visibleFrame {
                origin.x = min(max(origin.x, visible.minX), visible.maxX - window.frame.width)
                origin.y = min(max(origin.y, visible.minY), visible.maxY - window.frame.height)
            }
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }
        if takeFocus {
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderFront(nil)
        }
        whatsDifferentWindow = window
        finishWhatsDifferentDecision()
        model.start()
        whatsDifferentCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.whatsDifferentModel?.stop()
                self.whatsDifferentModel = nil
                if let observer = self.whatsDifferentCloseObserver {
                    NotificationCenter.default.removeObserver(observer)
                }
                self.whatsDifferentCloseObserver = nil
                self.whatsDifferentWindow = nil
                // Tips that waited for this window go next.
                DispatchQueue.main.async { C11TipCenter.shared.resume() }
            }
        }
    }

    // MARK: - Contextual tips (C11H-127 part 2)

    private var keptRunningReadyObservation: HCObservation?
    private var keptRunningRestored: [UUID: HCTerminalKey]?

    /// After a reopen: the restored terminals that are still the same live
    /// terminal kept running while c11 was closed. Counted once hc's
    /// inventory is ready and the panels have taken their lifecycles.
    private func scheduleKeptRunningTip() {
        installTipBlocker()
#if DEBUG
        // Guest screenshots: `C11_TIP_PREVIEW=remoteLabel` (or another tip
        // name) offers that tip a few seconds after launch, on the first
        // terminal or the window. Debug builds only.
        if let raw = ProcessInfo.processInfo.environment["C11_TIP_PREVIEW"], let tip = C11Tip(rawValue: raw) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self else { return }
                let terminal = self.allMainWindowWorkspaces().lazy
                    .flatMap { $0.panels.values }.compactMap { $0 as? TerminalPanel }.first
                C11TipCenter.shared.offer(tip, count: 3, machine: "Studio") { [weak self] in
                    if tip == .remoteLabel, let terminal { return C11TipCenter.hostedViewAnchor(terminal.hostedView) }
                    return C11TipCenter.windowAnchor(self?.tipWindow())
                }
            }
        }
#endif
        var restored: [UUID: HCTerminalKey] = [:]
        for workspace in allMainWindowWorkspaces() {
            for panel in workspace.panels.values {
                // A restored panel that already got a new terminal in this
                // launch (a recreation) did not keep running.
                guard let terminal = panel as? TerminalPanel, let identity = terminal.hcSession?.identity,
                      identity.origin == .restored, let key = identity.key,
                      HCPanelRestoreState.shared.entry(for: terminal.id)?.creation == nil else { continue }
                restored[terminal.id] = key
            }
        }
        guard !restored.isEmpty, let session = HCBackendComposition.shared.session else { return }
        keptRunningRestored = restored
        keptRunningReadyObservation = session.observe(on: .main) { [weak self] snapshot in
            guard case .ready = snapshot.readiness else { return }
            MainActor.assumeIsolated { self?.offerKeptRunningTip() }
        }
    }

    private func offerKeptRunningTip() {
        guard let restored = keptRunningRestored else { return }
        keptRunningRestored = nil
        keptRunningReadyObservation?.cancel()
        keptRunningReadyObservation = nil
        countKeptRunning(restored, attempt: 0)
    }

    /// Panels take the ready snapshot through their own observers, and a
    /// shard can answer later than the first. Count once no restored panel is
    /// still pending, or after ten seconds with whatever is live by then.
    private func countKeptRunning(_ restored: [UUID: HCTerminalKey], attempt: Int) {
        let pending = restored.keys.contains { panelID in
            switch terminalLifecycle(panelID: panelID) {
            case .unresolved?, .new?: return true
            default: return false
            }
        }
        if pending && attempt < 20 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.countKeptRunning(restored, attempt: attempt + 1)
            }
            return
        }
        let count = C11TipPolicy.survivors(restored: restored) { [weak self] panelID in
            guard case .live(let record)? = self?.terminalLifecycle(panelID: panelID) else { return nil }
            return record.key
        }
        guard count > 0 else { return }
        C11TipCenter.shared.offer(.keptRunning, count: count) { [weak self] in
            C11TipCenter.windowAnchor(self?.tipWindow())
        }
    }

    private func terminalLifecycle(panelID: UUID) -> HCLifecycle? {
        for workspace in allMainWindowWorkspaces() {
            if let terminal = workspace.panels[panelID] as? TerminalPanel { return terminal.hcSession?.lifecycle }
        }
        return nil
    }

    /// Tips wait for the What's different decision and window, and for the
    /// startup sheets that would cover them.
    private func installTipBlocker() {
        whatsDifferentDecisionPending = whatsDifferentDecisionPending || !didCompleteInitialSessionRestore
        C11TipCenter.shared.isBlocked = { [weak self] in
            guard let self else { return false }
            return self.whatsDifferentDecisionPending
                || self.whatsDifferentWindow?.isVisible == true
                || self.agentSkillsOnboardingWindow?.isVisible == true
                || self.tccPrimerWindow?.isVisible == true
        }
    }

    /// The main window a window-wide tip points into.
    func tipWindow() -> NSWindow? {
        let mains = Set(mainWindowContexts.values.compactMap { $0.window.map(ObjectIdentifier.init) })
        if let key = NSApp.keyWindow, mains.contains(ObjectIdentifier(key)) { return key }
        return mainWindowContexts.values.compactMap(\.window).first { $0.isVisible }
    }

    /// This Mac and every machine hc has added, with the terminal panels open
    /// on each across every window.
    private func whatsDifferentPlaces() -> [WhatsDifferentPlace] {
        var terminalMachines: [String?] = []
        for context in mainWindowContexts.values {
            for workspace in context.workspaceManager.workspaces {
                for panel in workspace.panels.values {
                    guard let terminal = panel as? TerminalPanel else { continue }
                    terminalMachines.append(terminal.hcRemoteTarget?.machine)
                }
            }
        }
        var machines: [String: Bool] = [:]
        for entry in HCMachineDirectory.shared.entries { machines[entry.machine] = entry.connected }
#if DEBUG
        // Guest screenshots: `C11_WHATS_DIFFERENT_SAMPLE=studio:3,linuxbox:0:down`
        // adds machines a sandbox guest cannot link. Debug builds only.
        if let sample = ProcessInfo.processInfo.environment["C11_WHATS_DIFFERENT_SAMPLE"] {
            let parsed = WhatsDifferentPlaces.sample(sample)
            machines.merge(parsed.machines) { _, new in new }
            terminalMachines += parsed.terminalMachines
        }
#endif
        return WhatsDifferentPlaces.build(machines: machines, terminalMachines: terminalMachines)
    }

    // MARK: - TCC primer onboarding

    /// See the note on `agentSkillsOnboardingWindow` for why this is a strong
    /// reference. Same AppKit retention gotcha applies.
    private var tccPrimerWindow: NSWindow?
    private var tccPrimerCloseObserver: NSObjectProtocol?
    private var fdaProbe: FullDiskAccessProbe?
    private var fdaActiveObserver: NSObjectProtocol?
    private var tccPrimerCoordinator: TCCPrimerCoordinator?

    /// First-run primer explaining why macOS is about to ask about folders.
    /// Consent-gated; the "Got it" button is the only thing that writes the
    /// persistent flag. Closing via the red button or Cmd-W counts as
    /// dismissed for the launch only.
    func presentTCCPrimerIfNeeded() {
        guard TCCPrimer.shouldPresent() else { return }
        presentTCCPrimer()
    }

    func presentTCCPrimer(onCompletion: (() -> Void)? = nil) {
        if let existing = tccPrimerWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 500),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = String(
            localized: "tccPrimer.windowTitle",
            defaultValue: "c11 and macOS permissions"
        )
        window.isReleasedWhenClosed = false
        window.level = .modalPanel
        let coordinator = TCCPrimerCoordinator()
        tccPrimerCoordinator = coordinator
        let rootView = TCCPrimerSheet(
            coordinator: coordinator,
            onGrantFDA: { [weak self] in self?.handleGrantFDA() },
            onContinueWithout: { [weak self, weak window] in
                self?.cancelFDAProbe()
                UserDefaults.standard.set(true, forKey: TCCPrimer.shownKey)
                window?.close()
            },
            onDismiss: { [weak self, weak window] in
                self?.cancelFDAProbe()
                window?.close()
            }
        )
        window.contentView = NSHostingView(rootView: rootView)
        window.center()
        window.makeKeyAndOrderFront(nil)
        tccPrimerWindow = window
        tccPrimerCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            TCCPrimer.markDismissedThisLaunch()
            self.cancelFDAProbe()
            self.tccPrimerCoordinator = nil
            if let observer = self.tccPrimerCloseObserver {
                NotificationCenter.default.removeObserver(observer)
            }
            self.tccPrimerCloseObserver = nil
            self.tccPrimerWindow = nil
            onCompletion?()
        }
    }

    private func handleGrantFDA() {
        TCCPrimer.openFullDiskAccessPane()
        startFDAProbeIfNeeded()
    }

    private func startFDAProbeIfNeeded() {
        guard fdaProbe == nil else { return }
        let probe = FullDiskAccessProbe(onGranted: { [weak self] in
            // Probe hops to the main queue before invoking this callback.
            // We're in MainActor's thread; assume the isolation rather than
            // posting another Task hop and risking ordering surprises.
            MainActor.assumeIsolated {
                self?.handleFDADetected()
            }
        })
        fdaProbe = probe
        probe.start()
        // didBecomeActive kicks an extra probe attempt so we get a fast
        // detection on the user's return from System Settings rather than
        // waiting up to the schedule's 10s ceiling.
        fdaActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.fdaProbe?.kick()
        }
    }

    private func cancelFDAProbe() {
        fdaProbe?.stop()
        fdaProbe = nil
        if let observer = fdaActiveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        fdaActiveObserver = nil
    }

    /// Called once on the main queue when the FDA probe observes a grant.
    /// Persists the shown flag, transitions the coordinator to the brief
    /// confirmation state, and closes the window after a 1.2s interstitial.
    /// MUST NOT call `NSApp.activate(ignoringOtherApps:)`,
    /// `makeKeyAndOrderFront(_:)`, or any other reactivation API: the user
    /// may still be in System Settings, and stealing focus from there is
    /// the exact failure mode this ticket is designed to avoid.
    private func handleFDADetected() {
        UserDefaults.standard.set(true, forKey: TCCPrimer.shownKey)
        cancelFDAProbe()
        tccPrimerCoordinator?.autoAdvanceState = .granted
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.tccPrimerWindow?.close()
        }
    }

    func spawnDefaultGridWhenReady(to workspace: Workspace) {
        runWhenInitialTerminalReady(in: workspace) { initialPanel in
            DefaultGridSettings.performDefaultGrid(
                on: workspace,
                initialPanel: initialPanel
            )
        }
    }

    private func runWhenInitialTerminalReady(
        in workspace: Workspace,
        _ action: @escaping (TerminalPanel) -> Void
    ) {
        if let terminalPanel = workspace.focusedTerminalPanel,
           terminalPanel.surface.surface != nil {
            action(terminalPanel)
            return
        }

        var resolved = false
        var readyObserver: NSObjectProtocol?
        var panelsCancellable: AnyCancellable?

        func finishIfReady() {
            guard !resolved,
                  let terminalPanel = workspace.focusedTerminalPanel,
                  terminalPanel.surface.surface != nil else { return }
            resolved = true
            if let readyObserver {
                NotificationCenter.default.removeObserver(readyObserver)
            }
            panelsCancellable?.cancel()
            action(terminalPanel)
        }

        panelsCancellable = workspace.$panels
            .map { _ in () }
            .sink { _ in finishIfReady() }
        readyObserver = NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: nil,
            queue: .main
        ) { note in
            guard let workspaceId = note.userInfo?["workspaceId"] as? UUID,
                  workspaceId == workspace.id else { return }
            finishIfReady()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if !resolved {
                if let readyObserver {
                    NotificationCenter.default.removeObserver(readyObserver)
                }
                panelsCancellable?.cancel()
                NSLog("Welcome quad: initial terminal not ready after 3.0s")
            }
        }
    }

    @objc func applyUpdateIfAvailable(_ sender: Any?) {
        updateViewModel.overrideState = nil
        updateController.installUpdate()
    }

    @objc func attemptUpdate(_ sender: Any?) {
        updateViewModel.overrideState = nil
        updateController.attemptUpdate()
    }

    func isCmuxCLIInstalledInPATH() -> Bool {
        CmuxCLIPathInstaller().isInstalled()
    }

    @objc func installCmuxCLIInPath(_ sender: Any?) {
        let installer = CmuxCLIPathInstaller()
        do {
            let outcome = try installer.install()
            var informativeText = String(localized: "cli.install.symlinkCreated", defaultValue: "Created symlink:\n\n\(outcome.destinationURL.path) -> \(outcome.sourceURL.path)")
            if outcome.usedAdministratorPrivileges {
                informativeText += "\n\n" + String(localized: "cli.install.adminRequired", defaultValue: "Administrator privileges were required to write to /usr/local/bin.")
            }
            presentCLIPathAlert(
                title: String(localized: "cli.installed", defaultValue: "c11 CLI Installed"),
                informativeText: informativeText,
                style: .informational
            )
        } catch {
            presentCLIPathAlert(
                title: String(localized: "cli.installFailed", defaultValue: "Couldn't Install c11 CLI"),
                informativeText: error.localizedDescription,
                style: .warning
            )
        }
    }

    @objc func uninstallCmuxCLIInPath(_ sender: Any?) {
        let installer = CmuxCLIPathInstaller()
        do {
            let outcome = try installer.uninstall()
            let prefix = outcome.removedExistingEntry
                ? String(localized: "cli.uninstall.removed", defaultValue: "Removed \(outcome.destinationURL.path).")
                : String(localized: "cli.uninstall.notFound", defaultValue: "No c11 CLI symlink was found at \(outcome.destinationURL.path).")
            var informativeText = prefix
            if outcome.usedAdministratorPrivileges {
                informativeText += "\n\n" + String(localized: "cli.uninstall.adminRequired", defaultValue: "Administrator privileges were required to modify /usr/local/bin.")
            }
            presentCLIPathAlert(
                title: String(localized: "cli.uninstalled", defaultValue: "c11 CLI Uninstalled"),
                informativeText: informativeText,
                style: .informational
            )
        } catch {
            presentCLIPathAlert(
                title: String(localized: "cli.uninstallFailed", defaultValue: "Couldn't Uninstall c11 CLI"),
                informativeText: error.localizedDescription,
                style: .warning
            )
        }
    }

    private func presentCLIPathAlert(
        title: String,
        informativeText: String,
        style: NSAlert.Style
    ) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = informativeText
        alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            _ = alert.runModal()
        }
    }

    @objc func restartSocketListener(_ sender: Any?) {
        guard workspaceManager != nil else {
            NSSound.beep()
            return
        }

        guard socketListenerConfigurationIfEnabled() != nil else {
            TerminalController.shared.stop()
            NSSound.beep()
            return
        }
        restartSocketListenerIfEnabled(source: "menu.command")
    }

    private func setupMenuBarExtra() {
        guard menuBarExtraController == nil else { return }
        let store = TerminalNotificationStore.shared
        menuBarExtraController = MenuBarExtraController(
            notificationStore: store,
            onShowMainWindow: { [weak self] in
                self?.showMainWindowFromMenuBar()
            },
            onShowNotifications: { [weak self] in
                self?.showNotificationsPopoverFromMenuBar()
            },
            onOpenNotification: { [weak self] notification in
                _ = self?.operatorOpenNotification(
                    workspaceId: notification.workspaceId,
                    surfaceId: notification.surfaceId,
                    notificationId: notification.id
                )
            },
            onOpenFlag: { [weak self] flag in
                _ = SocketCommandContext.withContext(nil) {
                    self?.openAttentionTarget(.init(workspaceID: flag.workspaceId, panelID: flag.surfaceId), notificationID: nil, cause: "menu",
                                         notifiesFailure: true)
                }
            },
            onJumpToLatestUnread: { [weak self] in
                self?.operatorJumpToLatestUnread()
            },
            onCheckForUpdates: { [weak self] in
                self?.checkForUpdates(nil)
            },
            onOpenPreferences: { [weak self] in
                self?.openPreferencesWindow(debugSource: "menuBarExtra")
            },
            onQuitApp: {
                NSApp.terminate(nil)
            }
        )
    }

    private func installMenuBarVisibilityObserver() {
        guard menuBarVisibilityObserver == nil else { return }
        menuBarVisibilityObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.syncMenuBarExtraVisibility()
            }
        }
    }

    private func syncMenuBarExtraVisibility(defaults: UserDefaults = .standard) {
        // C11-196: this runs on every `UserDefaults.didChangeNotification`, which
        // c11 emits constantly (window frames, sidebar widths, per-pane state).
        // Read the activation policy from `AppPresentationPolicy` rather than
        // `NSApp.activationPolicy()`; the latter is a synchronous XPC round trip
        // to `launchservicesd` and was captured blocking main for 23.8 s here.
        let shouldInstall = MenuBarExtraSettings.shouldInstallMenuBarExtra(
            activationPolicy: AppPresentationPolicy.effectiveActivationPolicy(),
            defaults: defaults
        )

        // Nothing to do when the resolved answer matches the installed state.
        // Skipping here also keeps `setupMenuBarExtra()` off the notification
        // storm's hot path.
        if shouldInstall == (menuBarExtraController != nil) { return }

        if shouldInstall {
            setupMenuBarExtra()
            return
        }

        menuBarExtraController?.removeFromMenuBar()
        menuBarExtraController = nil
    }

    @MainActor
    static func presentPreferencesWindow(
        navigationTarget: SettingsNavigationTarget? = nil,
        showFallbackSettingsWindow: @MainActor (SettingsNavigationTarget?) -> Void = { target in
            SettingsWindowController.shared.show(navigationTarget: target)
        },
        activateApplication: @MainActor () -> Void = { C11AppActivation.activateApp() }
    ) {
#if DEBUG
        dlog("settings.open.present path=customWindowDirect")
#endif
        showFallbackSettingsWindow(navigationTarget)
        activateApplication()
        if let window = SettingsWindowController.shared.window {
            window.orderFrontRegardless()
            window.makeKeyAndOrderFront(nil)
            DispatchQueue.main.async {
                window.orderFrontRegardless()
                window.makeKeyAndOrderFront(nil)
            }
        }
#if DEBUG
        dlog("settings.open.present activate=1")
#endif
    }

    @MainActor
    func openPreferencesWindow(debugSource: String, navigationTarget: SettingsNavigationTarget? = nil) {
#if DEBUG
        dlog("settings.open.request source=\(debugSource)")
#endif
        Self.presentPreferencesWindow(navigationTarget: navigationTarget)
    }

    @objc func openPreferencesWindow() {
        openPreferencesWindow(debugSource: "appDelegate")
    }

    /// A pending open request for the agent-config editor, set by
    /// `openAgentConfigEditor` and drained by the Settings section on appear.
    /// Covers the cold-first-mount race where the open notification would fire
    /// before any observer exists.
    @MainActor private(set) var pendingAgentConfigEditorFocus: (focus: AgentConfigEditorFocus, origin: AgentConfigEditorOrigin)?

    /// Read-and-clear the pending editor focus (nil if none).
    @MainActor
    func consumePendingAgentConfigEditorFocus() -> (focus: AgentConfigEditorFocus, origin: AgentConfigEditorOrigin)? {
        defer { pendingAgentConfigEditorFocus = nil }
        return pendingAgentConfigEditorFocus
    }

    /// C11-182 seam: open the Settings Saved Configs editor sheet, focused on a
    /// config or a new config. Navigates Settings to the Agents page, then posts
    /// the open-sheet notification the section observes (the warm-mount fast
    /// path) while also stashing the request for the section to drain on appear
    /// (the cold-mount path). The single call the C11-181 A-button popover's
    /// "Edit Launch Agents" row makes; `origin: .popover` lets the sheet order
    /// the Settings window out on close so the popover returns as the one
    /// visible surface.
    @MainActor
    func openAgentConfigEditor(focus: AgentConfigEditorFocus, origin: AgentConfigEditorOrigin = .popover) {
        pendingAgentConfigEditorFocus = (focus, origin)
        Self.presentPreferencesWindow(navigationTarget: .agents)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            AgentConfigEditorRequest.postOpen(focus: focus, origin: origin)
        }
    }

    /// The outcome of a "Save & Launch" attempt, so the editor can give inline
    /// feedback instead of silently no-op'ing (design C11-182 MINOR-5 resolution).
    enum SavedConfigLaunchResult {
        case launched
        case noWorkspace
        /// The recipe couldn't launch. Carries the launch path's own decline
        /// (C11-203 A1) so the editor states the actual reason — an empty
        /// resolved command, a surface that wouldn't open, an unknown harness —
        /// instead of one generic sentence for all three.
        case cannotLaunch(Workspace.AgentLaunchDecline)
    }

    /// C11-182 seam: launch a chosen saved config as a new agent surface in the
    /// current workspace ("Save & Launch"). Never silently no-ops — the caller
    /// keeps the sheet open and shows feedback for `.noWorkspace` (nothing to
    /// launch into) and `.cannotLaunch` (the launch path declined the recipe).
    /// `launchAgentSurface` resolves with the correct project overlay and reports
    /// whether it launched, so there is no duplicate resolution here.
    @MainActor
    func launchSavedAgentConfig(_ saved: SavedAgentConfig) -> SavedConfigLaunchResult {
        guard let workspace = workspaceManager?.selectedWorkspace,
              let pane = workspace.bonsplitController.focusedPaneId else {
            return .noWorkspace
        }
        // C11H-138: no saved machine and another one linked: ask over the main
        // terminal window (not Settings), launch after the choice. The sheet
        // closes now; a decline then reaches the operator as a notification.
        if saved.machine == nil,
           MachinePickerModel.shouldAsk(enabled: MachinePickerSettings.isEnabled(),
                                        machines: MachinePicker.liveMachines()) {
            let terminalWindow = workspaceManager.flatMap { mainWindow(for: $0) }
            terminalWindow?.makeKeyAndOrderFront(nil)
            workspace.launchAgentAskingMachine(inPane: pane, config: saved, window: terminalWindow,
                                               source: .configEditor) { [weak self] outcome in
                guard let decline = outcome.decline else { return }
                self?.notificationStore?.addNotification(
                    workspaceId: workspace.id, surfaceId: nil, title: saved.name, subtitle: "", body: decline.message
                )
            }
            return .launched
        }
        switch workspace.attemptAgentPanelLaunch(
            inPane: pane,
            explicitConfig: saved,
            source: .configEditor
        ) {
        case .launched:
            return .launched
        case .declined(let reason):
            return .cannotLaunch(reason)
        }
    }

    func refreshMenuBarExtraForDebug() {
        menuBarExtraController?.refreshForDebugControls()
    }

    func showMainWindowFromMenuBar() {
        let context: MainWindowContext? = {
            if let keyWindow = NSApp.keyWindow,
               let keyContext = contextForMainTerminalWindow(keyWindow) {
                return keyContext
            }
            if let mainWindow = NSApp.mainWindow,
               let mainContext = contextForMainTerminalWindow(mainWindow) {
                return mainContext
            }
            if let visibleContext = mainWindowContexts.values.first(where: { context in
                guard let window = resolvedWindow(for: context) else { return false }
                return window.isVisible && !window.isMiniaturized
            }) {
                return visibleContext
            }
            return mainWindowContexts.values.first
        }()

        let window: NSWindow? = {
            if let context {
                if let window = resolvedWindow(for: context) {
                    return window
                }
                discardOrphanedMainWindowContext(context)
            }
            let windowId = createMainWindow()
            return windowForMainWindowId(windowId)
        }()

        guard let window else {
            NSSound.beep()
            return
        }

        NSApp.unhide(nil)
        setActiveMainWindow(window)
        bringToFront(window)
    }

    func showNotificationsPopoverFromMenuBar() {
        let context: MainWindowContext? = {
            if let keyWindow = NSApp.keyWindow,
               let keyContext = contextForMainTerminalWindow(keyWindow) {
                return keyContext
            }
            if let first = mainWindowContexts.values.first {
                return first
            }
            let windowId = createMainWindow()
            return mainWindowContexts.values.first(where: { $0.windowId == windowId })
        }()

        if let context,
           let window = context.window ?? windowForMainWindowId(context.windowId) {
            setActiveMainWindow(window)
            bringToFront(window)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.titlebarAccessoryController.showNotificationsPopover(animated: false)
        }
    }

    #if DEBUG
    @objc func showUpdatePill(_ sender: Any?) {
        updateViewModel.debugOverrideText = nil
        updateViewModel.overrideState = .installing(.init(isAutoUpdate: true, retryTerminatingApplication: {}, dismiss: {}))
    }

    @objc func showUpdatePillRestartToUpdate(_ sender: Any?) {
        updateViewModel.debugOverrideText = nil
        updateViewModel.clearDetectedUpdate()
        updateViewModel.overrideState = .installing(.init(
            isAutoUpdate: false,
            applicationTerminated: false,
            retryTerminatingApplication: {},
            dismiss: {}
        ))
    }

    @objc func showUpdatePillLongNightly(_ sender: Any?) {
        updateViewModel.debugOverrideText = "Update Available: 0.32.0-nightly+20260216.abc1234"
        updateViewModel.overrideState = .notFound(.init(acknowledgement: {}))
    }

    @objc func showUpdatePillLoading(_ sender: Any?) {
        updateViewModel.debugOverrideText = nil
        updateViewModel.overrideState = .checking(.init(cancel: {}))
    }

    @objc func hideUpdatePill(_ sender: Any?) {
        updateViewModel.debugOverrideText = nil
        updateViewModel.overrideState = .idle
    }

    @objc func clearUpdatePillOverride(_ sender: Any?) {
        updateViewModel.debugOverrideText = nil
        updateViewModel.overrideState = nil
    }
#endif

    @objc func copyUpdateLogs(_ sender: Any?) {
        let logText = UpdateLogStore.shared.snapshot()
        let payload: String
        if logText.isEmpty {
            payload = "No update logs captured.\nLog file: \(UpdateLogStore.shared.logPath())"
        } else {
            payload = logText + "\nLog file: \(UpdateLogStore.shared.logPath())"
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(payload, forType: .string)
    }
    @objc func copyFocusLogs(_ sender: Any?) {
        let logText = FocusLogStore.shared.snapshot()
        let payload: String
        if logText.isEmpty {
            payload = "No focus logs captured.\nLog file: \(FocusLogStore.shared.logPath())"
        } else {
            payload = logText + "\nLog file: \(FocusLogStore.shared.logPath())"
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(payload, forType: .string)
    }

    private func sendTextWhenReady(_ text: String, to workspace: Workspace, beforeSend: (() -> Void)? = nil) {
        if let terminalPanel = workspace.focusedTerminalPanel, terminalPanel.surface.surface != nil {
            beforeSend?()
            terminalPanel.sendText(text)
            return
        }

        var resolved = false
        var readyObserver: NSObjectProtocol?
        var panelsCancellable: AnyCancellable?

        func finishIfReady() {
            guard !resolved,
                  let terminalPanel = workspace.focusedTerminalPanel,
                  terminalPanel.surface.surface != nil else { return }
            resolved = true
            if let readyObserver {
                NotificationCenter.default.removeObserver(readyObserver)
            }
            panelsCancellable?.cancel()
            beforeSend?()
            terminalPanel.sendText(text)
        }

        panelsCancellable = workspace.$panels
            .map { _ in () }
            .sink { _ in finishIfReady() }
        readyObserver = NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: nil,
            queue: .main
        ) { note in
            guard let workspaceId = note.userInfo?["workspaceId"] as? UUID,
                  workspaceId == workspace.id else { return }
            finishIfReady()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if !resolved {
                if let readyObserver {
                    NotificationCenter.default.removeObserver(readyObserver)
                }
                panelsCancellable?.cancel()
                NSLog("Command send: surface not ready after 3.0s")
            }
        }
    }

#if DEBUG
    private let debugColorWorkspaceTitlePrefix = "Debug Color - "
    private let debugPerfWorkspaceTitlePrefix = "Debug Perf - "
    private var debugStressWorkspaceCreationInProgress = false
    private var debugStressLagProbeEnabled = false
    private let debugStressWorkspaceCount = 20
    private let debugStressPaneCount = 4
    private let debugStressPanelsPerPane = 4
    private let debugStressYieldInterval = 4
    private let debugStressSurfaceLoadTimeoutSeconds: TimeInterval = 10.0

    @objc func openDebugScrollbackTab(_ sender: Any?) {
        guard let workspaceManager else { return }
        let workspace = workspaceManager.addTab()
        let config = GhosttyConfig.load()
        let lineCount = min(max(config.scrollbackLimit * 2, 2000), 60000)
        let command = "for i in {1..\(lineCount)}; do printf \"scrollback %06d\\n\" $i; done\n"
        sendTextWhenReady(command, to: workspace)
    }

    @objc func openDebugLoremTab(_ sender: Any?) {
        guard let workspaceManager else { return }
        let workspace = workspaceManager.addTab()
        let lineCount = 2000
        let base = "Lorem ipsum dolor sit amet, consectetur adipiscing elit. Sed do eiusmod tempor incididunt ut labore."
        var lines: [String] = []
        lines.reserveCapacity(lineCount)
        for index in 1...lineCount {
            lines.append(String(format: "%04d %@", index, base))
        }
        let payload = lines.joined(separator: "\n") + "\n"
        sendTextWhenReady(payload, to: workspace)
    }

    @objc func openDebugColorComparisonWorkspaces(_ sender: Any?) {
        guard let workspaceManager else { return }

        let palette = WorkspaceColorSettings.palette()
        guard !palette.isEmpty else { return }

        var existingByTitle: [String: Workspace] = [:]
        for workspace in workspaceManager.workspaces {
            guard let title = workspace.customTitle,
                  title.hasPrefix(debugColorWorkspaceTitlePrefix) else { continue }
            existingByTitle[title] = workspace
        }

        for entry in palette {
            let title = "\(debugColorWorkspaceTitlePrefix)\(entry.name)"
            let targetWorkspace: Workspace
            if let existing = existingByTitle[title] {
                targetWorkspace = existing
            } else {
                targetWorkspace = workspaceManager.addTab()
            }
            workspaceManager.setCustomTitle(workspaceId: targetWorkspace.id, title: title)
            workspaceManager.setWorkspaceColor(workspaceId: targetWorkspace.id, color: entry.hex)
        }
    }

    @objc func openDebugStressWorkspacesWithLoadedSurfaces(_ sender: Any?) {
        guard !debugStressWorkspaceCreationInProgress else { return }
        guard let workspaceManager else { return }

        debugStressLagProbeEnabled = true
        debugStressWorkspaceCreationInProgress = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.debugStressWorkspaceCreationInProgress = false }

            let totalStart = ProcessInfo.processInfo.systemUptime
            let originalSelectedWorkspaceId = workspaceManager.selectedWorkspaceId
            var created: [Workspace] = []
            created.reserveCapacity(self.debugStressWorkspaceCount)
            var layoutFailures = 0
            var cumulativeWorkspaceMs: Double = 0
            var slowWorkspaceCount = 0
            var worstWorkspaceMs: Double = 0

            dlog(
                "stress.setup.start workspaces=\(self.debugStressWorkspaceCount) panes=\(self.debugStressPaneCount) " +
                "tabsPerPane=\(self.debugStressPanelsPerPane) lagProbe=1"
            )

            for index in 0..<self.debugStressWorkspaceCount {
                let workspaceStart = ProcessInfo.processInfo.systemUptime
                let workspace = workspaceManager.addWorkspace(select: false, placementOverride: .end)
                created.append(workspace)
                workspaceManager.setCustomTitle(
                    workspaceId: workspace.id,
                    title: "\(self.debugPerfWorkspaceTitlePrefix)\(index + 1)"
                )

                if !(await self.configureDebugStressWorkspaceLayout(
                    workspace,
                    paneCount: self.debugStressPaneCount,
                    panelsPerPane: self.debugStressPanelsPerPane
                )) {
                    layoutFailures += 1
                }

                let workspaceMs = (ProcessInfo.processInfo.systemUptime - workspaceStart) * 1000.0
                cumulativeWorkspaceMs += workspaceMs
                worstWorkspaceMs = max(worstWorkspaceMs, workspaceMs)
                if workspaceMs >= 35 {
                    slowWorkspaceCount += 1
                }

                if workspaceMs >= 35 || ((index + 1) % 5 == 0) {
                    let pending = self.pendingDebugTerminalSurfaceCount(in: created)
                    dlog(
                        "stress.setup.workspace idx=\(index + 1)/\(self.debugStressWorkspaceCount) " +
                        "ms=\(String(format: "%.2f", workspaceMs)) failures=\(layoutFailures) pending=\(pending)"
                    )
                }

                if ((index + 1) % self.debugStressYieldInterval) == 0 {
                    await Task.yield()
                }
            }

            let creationElapsedMs = (ProcessInfo.processInfo.systemUptime - totalStart) * 1000.0
            let loadStats = await self.loadAllDebugStressWorkspacesForTerminalSurfaceReadiness(
                created,
                workspaceManager: workspaceManager
            )
            let totalElapsedMs = (ProcessInfo.processInfo.systemUptime - totalStart) * 1000.0
            let avgWorkspaceMs = created.isEmpty ? 0 : (cumulativeWorkspaceMs / Double(created.count))
            let expectedSurfaceCount = self.debugStressWorkspaceCount
                * self.debugStressPaneCount
                * self.debugStressPanelsPerPane
            if let originalSelectedWorkspaceId,
               workspaceManager.workspaces.contains(where: { $0.id == originalSelectedWorkspaceId }) {
                workspaceManager.selectedWorkspaceId = originalSelectedWorkspaceId
            }

            dlog(
                "stress.setup.done createMs=\(String(format: "%.2f", creationElapsedMs)) " +
                "loadMs=\(String(format: "%.2f", loadStats.elapsedMs)) loadedPanels=\(loadStats.loadedPanels) " +
                "loadFailures=\(loadStats.failedPanels) totalMs=\(String(format: "%.2f", totalElapsedMs)) " +
                "workspaceAvgMs=\(String(format: "%.2f", avgWorkspaceMs)) workspaceWorstMs=\(String(format: "%.2f", worstWorkspaceMs)) " +
                "workspaceSlowCount=\(slowWorkspaceCount) waitAttempts=\(loadStats.attempts) " +
                "pendingSurfaces=\(loadStats.pendingPanels) expectedSurfaces=\(expectedSurfaceCount)"
            )

            NSLog(
                "Debug stress workspaces: created=%d panesPerWorkspace=%d tabsPerPane=%d expectedSurfaces=%d layoutFailures=%d pendingSurfaces=%d createMs=%.2f loadMs=%.2f loadedPanels=%d failedPanels=%d totalMs=%.2f workspaceAvgMs=%.2f workspaceWorstMs=%.2f waitAttempts=%d",
                self.debugStressWorkspaceCount,
                self.debugStressPaneCount,
                self.debugStressPanelsPerPane,
                expectedSurfaceCount,
                layoutFailures,
                loadStats.pendingPanels,
                creationElapsedMs,
                loadStats.elapsedMs,
                loadStats.loadedPanels,
                loadStats.failedPanels,
                totalElapsedMs,
                avgWorkspaceMs,
                worstWorkspaceMs,
                loadStats.attempts
            )
        }
    }

    private func configureDebugStressWorkspaceLayout(
        _ workspace: Workspace,
        paneCount: Int,
        panelsPerPane: Int
    ) async -> Bool {
        guard let topLeftPanelId = workspace.focusedTerminalPanel?.id ?? workspace.focusedPanelId else {
            return false
        }
        guard let topRight = workspace.newTerminalSplit(
            from: topLeftPanelId,
            orientation: .horizontal,
            focus: false
        ) else {
            return false
        }
        await Task.yield()
        guard workspace.newTerminalSplit(
            from: topLeftPanelId,
            orientation: .vertical,
            focus: false
        ) != nil else {
            return false
        }
        await Task.yield()
        guard workspace.newTerminalSplit(
            from: topRight.id,
            orientation: .vertical,
            focus: false
        ) != nil else {
            return false
        }
        await Task.yield()

        let paneIds = workspace.bonsplitController.allPaneIds
        guard paneIds.count == paneCount else { return false }

        let additionalPanelsPerPane = max(0, panelsPerPane - 1)
        if additionalPanelsPerPane > 0 {
            for (paneIndex, paneId) in paneIds.enumerated() {
                for panelOffset in 0..<additionalPanelsPerPane {
                    guard workspace.newTerminalSurface(inPane: paneId, focus: false) != nil else {
                        return false
                    }
                    if ((panelOffset + 1) % debugStressYieldInterval) == 0 {
                        await Task.yield()
                    }
                }
                if ((paneIndex + 1) % debugStressYieldInterval) == 0 {
                    await Task.yield()
                }
            }
        }

        return true
    }

    private struct DebugStressPanelLoadStats {
        let pendingPanels: Int
        let loadedPanels: Int
        let failedPanels: Int
        let attempts: Int
        let elapsedMs: Double
    }

    private struct DebugStressTerminalLoadTarget {
        let workspace: Workspace
        let paneId: PaneID
        let bonsplitTabId: TabID
        let panelId: UUID
    }

    private func waitForDebugStressCondition(
        timeout: TimeInterval,
        installObservers: (@escaping () -> Void) -> [NSObjectProtocol],
        evaluate: @escaping () -> Bool
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            var observers: [NSObjectProtocol] = []
            var timeoutWorkItem: DispatchWorkItem?
            var finished = false

            func cleanup() {
                observers.forEach { NotificationCenter.default.removeObserver($0) }
                observers.removeAll()
                timeoutWorkItem?.cancel()
                timeoutWorkItem = nil
            }

            func finish(_ result: Bool) {
                guard !finished else { return }
                finished = true
                cleanup()
                continuation.resume(returning: result)
            }

            let trigger = {
                if evaluate() {
                    finish(true)
                }
            }

            observers = installObservers {
                DispatchQueue.main.async {
                    trigger()
                }
            }
            let workItem = DispatchWorkItem {
                finish(evaluate())
            }
            timeoutWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: workItem)
            trigger()
        }
    }

    private func loadAllDebugStressWorkspacesForTerminalSurfaceReadiness(
        _ workspaces: [Workspace],
        workspaceManager: WorkspaceManager
    ) async -> DebugStressPanelLoadStats {
        guard !workspaces.isEmpty else {
            return DebugStressPanelLoadStats(
                pendingPanels: 0,
                loadedPanels: 0,
                failedPanels: 0,
                attempts: 0,
                elapsedMs: 0
            )
        }

        let retainedWorkspaceIds = Set(workspaces.map(\.id))
        let loadStart = ProcessInfo.processInfo.systemUptime
        var attempts = 0
        var queuedTargets: [DebugStressTerminalLoadTarget] = []
        queuedTargets.reserveCapacity(
            workspaces.count * debugStressPaneCount * debugStressPanelsPerPane
        )

        workspaceManager.retainDebugWorkspaceLoads(for: retainedWorkspaceIds)
        defer { workspaceManager.releaseDebugWorkspaceLoads(for: retainedWorkspaceIds) }

        await Task.yield()
        forceDebugStressVisibleLayout()
        let mountedWorkspaceCount = await waitForDebugStressMountedWorkspaces(workspaces)

        for (workspaceIndex, workspace) in workspaces.enumerated() {
            for paneId in workspace.bonsplitController.allPaneIds {
                for bonsplitTab in workspace.bonsplitController.tabs(inPane: paneId) {
                    guard let panelId = workspace.tabIdFromBonsplitTabId(bonsplitTab.id),
                          workspace.panel(for: bonsplitTab.id) is TerminalPanel else {
                        continue
                    }
                    if workspace.preloadTerminalPanelForDebugStress(bonsplitTabId: bonsplitTab.id, inPane: paneId) != nil {
                        queuedTargets.append(
                            DebugStressTerminalLoadTarget(
                                workspace: workspace,
                                paneId: paneId,
                                bonsplitTabId: bonsplitTab.id,
                                panelId: panelId
                            )
                        )
                        attempts += 1
                    }
                }
            }

            dlog(
                "stress.setup.queue workspace=\(workspaceIndex + 1)/\(workspaces.count) " +
                "mounted=\(mountedWorkspaceCount)/\(workspaces.count) queued=\(queuedTargets.count)"
            )
            await Task.yield()
        }

        let waitResult = await waitForDebugStressTerminalPanelSurfaces(queuedTargets)
        attempts += waitResult.attempts
        let failedPanels = waitResult.pendingTargets.count
        let loadedPanels = max(0, queuedTargets.count - failedPanels)
        for target in waitResult.pendingTargets {
            dlog(
                "stress.setup.surfaceTimeout workspace=\(target.workspace.id.uuidString.prefix(5)) " +
                "panel=\(target.panelId.uuidString.prefix(5)) pane=\(target.paneId.id.uuidString.prefix(5))"
            )
        }

        let elapsedMs = (ProcessInfo.processInfo.systemUptime - loadStart) * 1000.0
        return DebugStressPanelLoadStats(
            pendingPanels: pendingDebugTerminalSurfaceCount(in: workspaces),
            loadedPanels: loadedPanels,
            failedPanels: failedPanels,
            attempts: attempts,
            elapsedMs: elapsedMs
        )
    }

    private func waitForDebugStressMountedWorkspaces(_ workspaces: [Workspace]) async -> Int {
        guard !workspaces.isEmpty else { return 0 }
        var mountedWorkspaceCount = 0
        let selectedWorkspaceId = workspaceManager?.selectedWorkspaceId

        let updateMountedCount = { [self] in
            self.forceDebugStressVisibleLayout()
            mountedWorkspaceCount = 0
            for workspace in workspaces {
                if workspace.id == selectedWorkspaceId {
                    workspace.scheduleDebugStressTerminalGeometryReconcile()
                } else {
                    workspace.requestBackgroundTerminalSurfaceStartIfNeeded()
                }
                if workspace.panels.values.contains(where: { panel in
                    guard let terminalPanel = panel as? TerminalPanel else { return false }
                    return terminalPanel.hostedView.superview != nil || terminalPanel.surface.surface != nil
                }) {
                    mountedWorkspaceCount += 1
                }
            }
        }
        let _ = await waitForDebugStressCondition(
            timeout: 0.25,
            installObservers: { trigger in
                [
                    NotificationCenter.default.addObserver(
                        forName: .terminalSurfaceDidBecomeReady,
                        object: nil,
                        queue: .main
                    ) { _ in
                        trigger()
                    },
                    NotificationCenter.default.addObserver(
                        forName: .terminalSurfaceHostedViewDidMoveToWindow,
                        object: nil,
                        queue: .main
                    ) { _ in
                        trigger()
                    },
                    NotificationCenter.default.addObserver(
                        forName: NSWindow.didUpdateNotification,
                        object: nil,
                        queue: .main
                    ) { _ in
                        trigger()
                    }
                ]
            },
            evaluate: {
                updateMountedCount()
                return mountedWorkspaceCount == workspaces.count
            }
        )

        dlog("stress.setup.mount mounted=\(mountedWorkspaceCount)/\(workspaces.count)")
        return mountedWorkspaceCount
    }

    private func waitForDebugStressTerminalPanelSurfaces(
        _ targets: [DebugStressTerminalLoadTarget]
    ) async -> (pendingTargets: [DebugStressTerminalLoadTarget], attempts: Int) {
        guard !targets.isEmpty else {
            return (pendingTargets: [], attempts: 0)
        }

        let deadline = Date().addingTimeInterval(debugStressSurfaceLoadTimeoutSeconds)
        let selectedWorkspaceId = workspaceManager?.selectedWorkspaceId
        var pendingTargets = targets
        var attempts = 0
        var eventCount = 0

        func refreshPendingTargets() {
            self.forceDebugStressVisibleLayout()
            var nextPending: [DebugStressTerminalLoadTarget] = []
            nextPending.reserveCapacity(pendingTargets.count)
            var startedThisPass = 0

            for target in pendingTargets {
                guard let terminalPanel = target.workspace.panel(for: target.bonsplitTabId) as? TerminalPanel else {
                    nextPending.append(target)
                    continue
                }
                if terminalPanel.surface.surface != nil {
                    continue
                }

                let hostedView = terminalPanel.hostedView
                let shouldReconcileVisibleSelection =
                    target.workspace.id == selectedWorkspaceId &&
                    terminalPanel.surface.isViewInWindow &&
                    hostedView.superview != nil

                if shouldReconcileVisibleSelection {
                    target.workspace.scheduleDebugStressTerminalGeometryReconcile()
                    terminalPanel.requestViewReattach()
                }
                terminalPanel.surface.requestBackgroundSurfaceStartIfNeeded()
                startedThisPass += 1
                nextPending.append(target)
            }

            eventCount += 1
            if nextPending.count != pendingTargets.count || startedThisPass > 0 || eventCount == 1 {
                dlog(
                    "stress.setup.await event=\(eventCount) pending=\(nextPending.count) " +
                    "started=\(startedThisPass)"
                )
            }
            attempts += startedThisPass
            pendingTargets = nextPending
        }
        refreshPendingTargets()
        let remaining = deadline.timeIntervalSinceNow
        if remaining > 0, !pendingTargets.isEmpty {
            let _ = await waitForDebugStressCondition(
                timeout: remaining,
                installObservers: { trigger in
                    [
                        NotificationCenter.default.addObserver(
                            forName: .terminalSurfaceDidBecomeReady,
                            object: nil,
                            queue: .main
                        ) { _ in
                            trigger()
                        },
                        NotificationCenter.default.addObserver(
                            forName: .terminalSurfaceHostedViewDidMoveToWindow,
                            object: nil,
                            queue: .main
                        ) { _ in
                            trigger()
                        },
                        NotificationCenter.default.addObserver(
                            forName: NSWindow.didUpdateNotification,
                            object: nil,
                            queue: .main
                        ) { _ in
                            trigger()
                        }
                    ]
                },
                evaluate: {
                    refreshPendingTargets()
                    return pendingTargets.isEmpty
                }
            )
        }

        return (pendingTargets: pendingTargets, attempts: attempts)
    }

    private func forceDebugStressVisibleLayout() {
        if let activeWindow = NSApp.keyWindow ?? NSApp.mainWindow {
            activeWindow.contentView?.layoutSubtreeIfNeeded()
            activeWindow.contentView?.displayIfNeeded()
            return
        }

        for (windowIndex, window) in NSApp.windows.enumerated() {
            window.contentView?.layoutSubtreeIfNeeded()
            if windowIndex == 0 {
                window.contentView?.displayIfNeeded()
            }
        }
    }

    private func pendingDebugTerminalSurfaceCount(in workspaces: [Workspace]) -> Int {
        var pending = 0
        for workspace in workspaces {
            for panel in workspace.panels.values {
                guard let terminalPanel = panel as? TerminalPanel else { continue }
                if terminalPanel.surface.surface == nil {
                    pending += 1
                }
            }
        }
        return pending
    }

    private func debugStressLagSnapshot() -> (
        workspaceCount: Int,
        terminalPanelCount: Int,
        loadedSurfaceCount: Int,
        selectedWorkspace: String
    ) {
        guard let workspaceManager else {
            return (0, 0, 0, "nil")
        }
        var terminalPanelCount = 0
        var loadedSurfaceCount = 0
        for workspace in workspaceManager.workspaces {
            for panel in workspace.panels.values {
                guard let terminalPanel = panel as? TerminalPanel else { continue }
                terminalPanelCount += 1
                if terminalPanel.surface.surface != nil {
                    loadedSurfaceCount += 1
                }
            }
        }
        let selectedWorkspace = workspaceManager.selectedWorkspaceId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        return (
            workspaceManager.workspaces.count,
            terminalPanelCount,
            loadedSurfaceCount,
            selectedWorkspace
        )
    }

    private func logSlowShortcutMonitorLatencyIfNeeded(
        event: NSEvent,
        handledByShortcut: Bool,
        elapsedMs: Double
    ) {
        guard debugStressLagProbeEnabled else { return }
        guard event.type == .keyDown else { return }

        let normalizedFlags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        let isPlainTyping = normalizedFlags.isDisjoint(with: [.command, .control, .option])
        let thresholdMs: Double = event.isARepeat ? 1.5 : (isPlainTyping ? 2.5 : 6.0)
        guard elapsedMs >= thresholdMs else { return }

        let snapshot = debugStressLagSnapshot()
        dlog(
            "stress.inputLag path=appMonitor ms=\(String(format: "%.2f", elapsedMs)) " +
            "threshold=\(String(format: "%.2f", thresholdMs)) handled=\(handledByShortcut ? 1 : 0) " +
            "plain=\(isPlainTyping ? 1 : 0) repeat=\(event.isARepeat ? 1 : 0) keyCode=\(event.keyCode) " +
            "mods=\(event.modifierFlags.rawValue) workspaces=\(snapshot.workspaceCount) " +
            "terminals=\(snapshot.terminalPanelCount) surfacesReady=\(snapshot.loadedSurfaceCount) " +
            "selected=\(snapshot.selectedWorkspace)"
        )
    }

    @objc func triggerSentryTestCrash(_ sender: Any?) {
        SentrySDK.crash()
    }
#endif

#if DEBUG
    private func setupJumpUnreadUITestIfNeeded() {
        guard !didSetupJumpUnreadUITest else { return }
        didSetupJumpUnreadUITest = true
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" else { return }
        guard let notificationStore else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                // In UI tests, the initial SwiftUI `WindowGroup` window can lag behind launch. Wait for a
                // registered main terminal window context so notifications can be routed back correctly.
                let deadline = Date().addingTimeInterval(8.0)
                @MainActor func waitForContext(_ completion: @escaping (MainWindowContext) -> Void) {
                    if let context = self.mainWindowContexts.values.first,
                       context.window != nil {
                        completion(context)
                        return
                    }
                    guard Date() < deadline else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        Task { @MainActor in
                            waitForContext(completion)
                        }
                    }
                }

                waitForContext { context in
                    let workspaceManager = context.workspaceManager
                    let initialIndex = workspaceManager.workspaces.firstIndex(where: { $0.id == workspaceManager.selectedWorkspaceId }) ?? 0
                    let workspace = workspaceManager.addTab()
                    guard let initialPanelId = workspace.focusedPanelId else { return }

                    _ = workspaceManager.newSplit(workspaceId: workspace.id, surfaceId: initialPanelId, direction: .right)
                    guard let targetPanelId = workspace.focusedPanelId else { return }
                    // Find another panel that's not the currently focused one
                    let otherPanelId = workspace.panels.keys.first(where: { $0 != targetPanelId })
                    if let otherPanelId {
                        workspace.focusPanel(otherPanelId)
                    }

                    // Avoid flakiness in the VM where focus can lag selection by a tick, which would
                    // cause notification suppression to incorrectly drop this UI-test notification.
                    let prevOverride = AppFocusState.overrideIsFocused
                    AppFocusState.overrideIsFocused = false
                    notificationStore.addNotification(
                        workspaceId: workspace.id,
                        surfaceId: targetPanelId,
                        title: "JumpToUnread",
                        subtitle: "",
                        body: ""
                    )
                    AppFocusState.overrideIsFocused = prevOverride

                    self.writeJumpUnreadTestData([
                        "expectedWorkspaceId": workspace.id.uuidString,
                        "expectedTabId": targetPanelId.uuidString
                    ])

                    workspaceManager.selectWorkspace(at: initialIndex)
                }
            }
        }
    }

    func recordJumpToUnreadFocus(workspaceId: UUID, surfaceId: UUID) {
        writeJumpUnreadTestData([
            "focusedWorkspaceId": workspaceId.uuidString,
            "focusedTabId": surfaceId.uuidString
        ])
    }

    func armJumpUnreadFocusRecord(workspaceId: UUID, surfaceId: UUID) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_JUMP_UNREAD_PATH"], !path.isEmpty else { return }
        jumpUnreadFocusExpectation = (workspaceId: workspaceId, surfaceId: surfaceId)
        installJumpUnreadFocusObserverIfNeeded()
    }

    func recordJumpUnreadFocusIfExpected(workspaceId: UUID, surfaceId: UUID) {
        guard let expectation = jumpUnreadFocusExpectation else { return }
        guard expectation.workspaceId == workspaceId && expectation.surfaceId == surfaceId else { return }
        jumpUnreadFocusExpectation = nil
        recordJumpToUnreadFocus(workspaceId: workspaceId, surfaceId: surfaceId)
        if let jumpUnreadFocusObserver {
            NotificationCenter.default.removeObserver(jumpUnreadFocusObserver)
            self.jumpUnreadFocusObserver = nil
        }
    }

    private func installJumpUnreadFocusObserverIfNeeded() {
        guard jumpUnreadFocusObserver == nil else { return }
        jumpUnreadFocusObserver = NotificationCenter.default.addObserver(
            forName: .ghosttyDidFocusSurface,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let workspaceId = notification.userInfo?[GhosttyNotificationKey.workspaceId] as? UUID else { return }
            guard let surfaceId = notification.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID else { return }
            self.recordJumpUnreadFocusIfExpected(workspaceId: workspaceId, surfaceId: surfaceId)
        }
    }

    private func writeJumpUnreadTestData(_ updates: [String: String]) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_JUMP_UNREAD_PATH"], !path.isEmpty else { return }
        var payload = loadJumpUnreadTestData(at: path)
        for (key, value) in updates {
            payload[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func loadJumpUnreadTestData(at path: String) -> [String: String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return object
    }

    private func setupGotoSplitUITestIfNeeded() {
        guard !didSetupGotoSplitUITest else { return }
        didSetupGotoSplitUITest = true
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_GOTO_SPLIT_SETUP"] == "1" else { return }
        guard workspaceManager != nil else { return }

        let useGhosttyConfig = env["CMUX_UI_TEST_GOTO_SPLIT_USE_GHOSTTY_CONFIG"] == "1"

        if useGhosttyConfig {
            // Keep the test hermetic: ensure the app does not accidentally pass using a persisted
            // KeyboardShortcutSettings override instead of the Ghostty config-trigger path.
            UserDefaults.standard.removeObject(forKey: KeyboardShortcutSettings.focusLeftKey)
            UserDefaults.standard.removeObject(forKey: KeyboardShortcutSettings.focusRightKey)
            UserDefaults.standard.removeObject(forKey: KeyboardShortcutSettings.focusUpKey)
            UserDefaults.standard.removeObject(forKey: KeyboardShortcutSettings.focusDownKey)
        } else {
            // For this UI test we want a letter-based shortcut (Cmd+Ctrl+H) to drive pane navigation,
            // since arrow keys can't be recorded by the shortcut recorder.
            KeyboardShortcutSettings.setShortcut(
                StoredShortcut(key: "h", command: true, shift: false, option: false, control: true),
                for: .focusLeft
            )
            KeyboardShortcutSettings.setShortcut(
                StoredShortcut(key: "l", command: true, shift: false, option: false, control: true),
                for: .focusRight
            )
            KeyboardShortcutSettings.setShortcut(
                StoredShortcut(key: "k", command: true, shift: false, option: false, control: true),
                for: .focusUp
            )
            KeyboardShortcutSettings.setShortcut(
                StoredShortcut(key: "j", command: true, shift: false, option: false, control: true),
                for: .focusDown
            )
        }

        installGotoSplitUITestFocusObserversIfNeeded()

        // On the VM, launching/initializing multiple windows can occasionally take longer than a
        // few seconds; keep the deadline generous so the test doesn't flake.
        let deadline = Date().addingTimeInterval(20.0)
        func hasMainTerminalWindow() -> Bool {
            NSApp.windows.contains { window in
                guard let raw = window.identifier?.rawValue else { return false }
                return raw == "cmux.main" || raw.hasPrefix("cmux.main.")
            }
        }

        func runSetupWhenWindowReady() {
            guard Date() < deadline else {
                writeGotoSplitTestData(["setupError": "Timed out waiting for main window"])
                return
            }
            guard hasMainTerminalWindow() else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    runSetupWhenWindowReady()
                }
                return
            }
            guard let workspaceManager = self.workspaceManager else { return }

            let workspace = workspaceManager.addTab()
            guard let initialPanelId = workspace.focusedPanelId else {
                self.writeGotoSplitTestData(["setupError": "Missing initial panel id"])
                return
            }

            let url = URL(string: "https://example.com")
            guard let browserPanelId = workspaceManager.newBrowserSplit(
                workspaceId: workspace.id,
                fromPanelId: initialPanelId,
                orientation: .horizontal,
                url: url
            ) else {
                self.writeGotoSplitTestData(["setupError": "Failed to create browser split"])
                return
            }

            self.focusWebViewForGotoSplitUITest(workspace: workspace, browserPanelId: browserPanelId)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard self != nil else { return }
            runSetupWhenWindowReady()
        }
    }

    private func setupBonsplitTabDragUITestIfNeeded() {
        guard !didSetupBonsplitTabDragUITest else { return }
        didSetupBonsplitTabDragUITest = true
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_BONSPLIT_TAB_DRAG_SETUP"] == "1" else { return }
        guard workspaceManager != nil else { return }
        let startWithHiddenSidebar = env["CMUX_UI_TEST_BONSPLIT_START_WITH_HIDDEN_SIDEBAR"] == "1"

        let deadline = Date().addingTimeInterval(20.0)
        func hasMainTerminalWindow() -> Bool {
            NSApp.windows.contains { window in
                guard let raw = window.identifier?.rawValue else { return false }
                return raw == "cmux.main" || raw.hasPrefix("cmux.main.")
            }
        }

        func runSetupWhenWindowReady() {
            guard Date() < deadline else {
                writeBonsplitTabDragUITestData(["setupError": "Timed out waiting for main window"])
                return
            }
            guard hasMainTerminalWindow() else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    runSetupWhenWindowReady()
                }
                return
            }
            if let mainWindow = NSApp.windows.first(where: { window in
                guard let raw = window.identifier?.rawValue else { return false }
                return raw == "cmux.main" || raw.hasPrefix("cmux.main.")
            }) {
                let screenFrame = mainWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
                if let screenFrame {
                    let targetSize = NSSize(width: min(960, screenFrame.width - 80), height: min(720, screenFrame.height - 80))
                    let targetOrigin = NSPoint(
                        x: screenFrame.minX + 40,
                        y: screenFrame.maxY - 40 - targetSize.height
                    )
                    let targetFrame = NSRect(origin: targetOrigin, size: targetSize)
                    if !mainWindow.frame.equalTo(targetFrame) {
                        mainWindow.setFrame(targetFrame, display: true)
                    }
                }
            }
            guard let workspaceManager = self.workspaceManager,
                  let workspace = workspaceManager.selectedWorkspace ?? workspaceManager.workspaces.first,
                  let alphaPanelId = workspace.focusedPanelId else {
                self.writeBonsplitTabDragUITestData(["setupError": "Missing initial workspace or panel"])
                return
            }

            let workspaceTitle = "UITest Workspace"
            let alphaTitle = "UITest Alpha"
            let betaTitle = "UITest Beta"
            workspaceManager.setCustomTitle(workspaceId: workspace.id, title: workspaceTitle)
            workspace.setPanelCustomTitle(panelId: alphaPanelId, title: alphaTitle)
            workspaceManager.newSurface()

            guard let betaPanelId = workspace.focusedPanelId, betaPanelId != alphaPanelId else {
                self.writeBonsplitTabDragUITestData(["setupError": "Failed to create second surface"])
                return
            }

            workspace.setPanelCustomTitle(panelId: betaPanelId, title: betaTitle)
            if startWithHiddenSidebar {
                self.sidebarState?.isVisible = false
            }
            self.writeBonsplitTabDragUITestData([
                "ready": "1",
                "sidebarVisible": startWithHiddenSidebar ? "0" : "1",
                "workspaceId": workspace.id.uuidString,
                "workspaceTitle": workspaceTitle,
                "alphaTitle": alphaTitle,
                "betaTitle": betaTitle,
                "alphaTabId": alphaPanelId.uuidString,
                "betaTabId": betaPanelId.uuidString,
            ])
            self.startBonsplitTabDragUITestRecorder(
                workspaceId: workspace.id,
                alphaPanelId: alphaPanelId,
                betaPanelId: betaPanelId
            )
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard self != nil else { return }
            runSetupWhenWindowReady()
        }
    }

    private func bonsplitTabDragUITestDataPath() -> String? {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_BONSPLIT_TAB_DRAG_SETUP"] == "1",
              let path = env["CMUX_UI_TEST_BONSPLIT_TAB_DRAG_PATH"],
              !path.isEmpty else {
            return nil
        }
        return path
    }

    private func startBonsplitTabDragUITestRecorder(
        workspaceId: UUID,
        alphaPanelId: UUID,
        betaPanelId: UUID
    ) {
        bonsplitTabDragUITestRecorder?.cancel()
        bonsplitTabDragUITestRecorder = nil

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.recordBonsplitTabDragUITestState(
                workspaceId: workspaceId,
                alphaPanelId: alphaPanelId,
                betaPanelId: betaPanelId
            )
        }
        bonsplitTabDragUITestRecorder = timer
        timer.resume()
    }

    private func recordBonsplitTabDragUITestState(
        workspaceId: UUID,
        alphaPanelId: UUID,
        betaPanelId: UUID
    ) {
        guard let workspaceManager else { return }
        guard let workspace = (workspaceManager.workspaces.first { $0.id == workspaceId } ?? workspaceManager.selectedWorkspace ?? workspaceManager.workspaces.first) else {
            return
        }

        let trackedPaneId = workspace.paneId(forPanelId: alphaPanelId)
            ?? workspace.paneId(forPanelId: betaPanelId)
            ?? workspace.bonsplitController.focusedPaneId
            ?? workspace.bonsplitController.allPaneIds.first
        guard let trackedPaneId else { return }

        let titles: [String] = workspace.bonsplitController.tabs(inPane: trackedPaneId).compactMap { bonsplitTab in
            guard let panelId = workspace.tabIdFromBonsplitTabId(bonsplitTab.id) else { return nil }
            return workspace.panelTitle(panelId: panelId)
        }
        let selectedTitle = workspace.bonsplitController.selectedTab(inPane: trackedPaneId)
            .flatMap { workspace.tabIdFromBonsplitTabId($0.id) }
            .flatMap { workspace.panelTitle(panelId: $0) } ?? ""

        writeBonsplitTabDragUITestData([
            "trackedAreaId": trackedPaneId.description,
            "trackedAreaTabTitles": titles.joined(separator: "|"),
            "trackedAreaTabCount": String(titles.count),
            "trackedAreaSelectedTitle": selectedTitle,
        ])
    }

    private func writeBonsplitTabDragUITestData(_ updates: [String: String]) {
        guard let path = bonsplitTabDragUITestDataPath() else { return }
        var payload = loadBonsplitTabDragUITestData(at: path)
        for (key, value) in updates {
            payload[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func loadBonsplitTabDragUITestData(at path: String) -> [String: String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return object
    }
    private func isGotoSplitUITestRecordingEnabled() -> Bool {
        let env = ProcessInfo.processInfo.environment
        return env["CMUX_UI_TEST_GOTO_SPLIT_SETUP"] == "1" || env["CMUX_UI_TEST_GOTO_SPLIT_RECORD_ONLY"] == "1"
    }

    private func gotoSplitUITestDataPath() -> String? {
        guard isGotoSplitUITestRecordingEnabled() else { return nil }
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_GOTO_SPLIT_PATH"], !path.isEmpty else { return nil }
        return path
    }

    private func gotoSplitFindStateSnapshot(for workspace: Workspace) -> [String: String] {
        var updates: [String: String] = [
            "focusedAreaId": workspace.bonsplitController.focusedPaneId?.description ?? ""
        ]

        if let focusedPanelId = workspace.focusedPanelId {
            updates["focusedTabId"] = focusedPanelId.uuidString
            if let terminal = workspace.terminalPanel(for: focusedPanelId) {
                updates["focusedTabKind"] = "terminal"
                updates["focusedTerminalFindNeedle"] = terminal.searchState?.needle ?? ""
                updates["focusedBrowserFindNeedle"] = ""
            } else if let browser = workspace.browserPanel(for: focusedPanelId) {
                updates["focusedTabKind"] = "browser"
                updates["focusedBrowserFindNeedle"] = browser.searchState?.needle ?? ""
                updates["focusedTerminalFindNeedle"] = ""
            } else {
                updates["focusedTabKind"] = "other"
                updates["focusedTerminalFindNeedle"] = ""
                updates["focusedBrowserFindNeedle"] = ""
            }
        } else {
            updates["focusedTabId"] = ""
            updates["focusedTabKind"] = "none"
            updates["focusedTerminalFindNeedle"] = ""
            updates["focusedBrowserFindNeedle"] = ""
        }

        let terminalWithFind = workspace.panels.values
            .compactMap { $0 as? TerminalPanel }
            .first(where: { $0.searchState != nil })
        updates["terminalFindTabId"] = terminalWithFind?.id.uuidString ?? ""
        updates["terminalFindNeedle"] = terminalWithFind?.searchState?.needle ?? ""

        let browserWithFind = workspace.panels.values
            .compactMap { $0 as? BrowserPanel }
            .first(where: { $0.searchState != nil })
        updates["browserFindTabId"] = browserWithFind?.id.uuidString ?? ""
        updates["browserFindNeedle"] = browserWithFind?.searchState?.needle ?? ""

        return updates
    }

    private func focusWebViewForGotoSplitUITest(workspace: Workspace, browserPanelId: UUID) {
        guard let browserPanel = workspace.browserPanel(for: browserPanelId) else {
            writeGotoSplitTestData([
                "webViewFocused": "false",
                "setupError": "Browser panel missing"
            ])
            return
        }

        var resolved = false
        var observers: [NSObjectProtocol] = []
        var panelsCancellable: AnyCancellable?

        func cleanup() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            panelsCancellable?.cancel()
        }

        func recordFocusedState() {
            guard !resolved else { return }
            guard let panel = workspace.browserPanel(for: browserPanelId) else {
                resolved = true
                cleanup()
                writeGotoSplitTestData([
                    "webViewFocused": "false",
                    "setupError": "Browser panel missing"
                ])
                return
            }

            workspace.focusPanel(browserPanelId)

            guard isWebViewFocused(panel),
                  let (browserPaneId, terminalPaneId) = paneIdsForGotoSplitUITest(
                    workspace: workspace,
                    browserPanelId: browserPanelId
                  ) else {
                return
            }

            resolved = true
            cleanup()
            writeGotoSplitTestData([
                "browserTabId": browserPanelId.uuidString,
                "browserAreaId": browserPaneId.description,
                "terminalAreaId": terminalPaneId.description,
                "initialAreaCount": String(workspace.bonsplitController.allPaneIds.count),
                "focusedAreaId": workspace.bonsplitController.focusedPaneId?.description ?? "",
                "ghosttyGotoSplitLeftShortcut": ghosttyGotoSplitLeftShortcut?.displayString ?? "",
                "ghosttyGotoSplitRightShortcut": ghosttyGotoSplitRightShortcut?.displayString ?? "",
                "ghosttyGotoSplitUpShortcut": ghosttyGotoSplitUpShortcut?.displayString ?? "",
                "ghosttyGotoSplitDownShortcut": ghosttyGotoSplitDownShortcut?.displayString ?? "",
                "webViewFocused": "true"
            ])
            if ProcessInfo.processInfo.environment["CMUX_UI_TEST_GOTO_SPLIT_INPUT_SETUP"] == "1" {
                setupFocusedInputForGotoSplitUITest(panel: panel)
            }
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: .browserDidBecomeFirstResponderWebView,
            object: nil,
            queue: .main
        ) { _ in
            recordFocusedState()
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidFocusSurface,
            object: nil,
            queue: .main
        ) { note in
            guard let surfaceId = note.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID,
                  surfaceId == browserPanelId else { return }
            recordFocusedState()
        })
        panelsCancellable = workspace.$panels
            .map { _ in () }
            .sink { _ in recordFocusedState() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
            guard let self else { return }
            if !resolved {
                cleanup()
                self.writeGotoSplitTestData([
                    "webViewFocused": "false",
                    "setupError": "Timed out waiting for WKWebView focus"
                ])
            }
        }

        recordFocusedState()
    }

    private func isWebViewFocused(_ panel: BrowserPanel) -> Bool {
        guard let window = panel.webView.window else { return false }
        guard let fr = window.firstResponder as? NSView else { return false }
        return fr.isDescendant(of: panel.webView)
    }

    private func paneIdsForGotoSplitUITest(workspace: Workspace, browserPanelId: UUID) -> (browser: PaneID, terminal: PaneID)? {
        let paneIds = workspace.bonsplitController.allPaneIds
        guard paneIds.count >= 2 else { return nil }

        var browserPane: PaneID?
        var terminalPane: PaneID?
        for paneId in paneIds {
            guard let selected = workspace.bonsplitController.selectedTab(inPane: paneId),
                  let panelId = workspace.tabIdFromBonsplitTabId(selected.id) else { continue }
            if panelId == browserPanelId {
                browserPane = paneId
            } else if terminalPane == nil {
                terminalPane = paneId
            }
        }

        guard let browserPane, let terminalPane else { return nil }
        return (browserPane, terminalPane)
    }

    private func installGotoSplitUITestFocusObserversIfNeeded() {
        guard gotoSplitUITestObservers.isEmpty else { return }

        gotoSplitUITestObservers.append(NotificationCenter.default.addObserver(
            forName: .browserFocusAddressBar,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let panelId = notification.object as? UUID else { return }
            self.recordGotoSplitUITestWebViewFocus(panelId: panelId, key: "webViewFocusedAfterAddressBarFocus")
            self.recordGotoSplitUITestActiveElement(panelId: panelId, keyPrefix: "addressBarFocus")
        })

        gotoSplitUITestObservers.append(NotificationCenter.default.addObserver(
            forName: .browserDidExitAddressBar,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let panelId = notification.object as? UUID else { return }
            self.recordGotoSplitUITestWebViewFocus(panelId: panelId, key: "webViewFocusedAfterAddressBarExit")
            self.recordGotoSplitUITestActiveElement(panelId: panelId, keyPrefix: "addressBarExit")
        })
    }

    private func recordGotoSplitUITestWebViewFocus(panelId: UUID, key: String) {
        guard let workspaceManager,
              let workspace = workspaceManager.selectedWorkspace,
              let panel = workspace.browserPanel(for: panelId) else {
            return
        }

        guard key.contains("Exit") else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.writeGotoSplitTestData([
                    key: self.isWebViewFocused(panel) ? "true" : "false",
                    "\(key)TabId": panelId.uuidString
                ])
            }
            return
        }

        var resolved = false
        var observers: [NSObjectProtocol] = []
        var panelsCancellable: AnyCancellable?

        func cleanup() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            panelsCancellable?.cancel()
            panelsCancellable = nil
        }

        @MainActor
        func finish(with focused: Bool) {
            guard !resolved else { return }
            resolved = true
            cleanup()
            self.writeGotoSplitTestData([
                key: focused ? "true" : "false",
                "\(key)TabId": panelId.uuidString
            ])
        }

        @MainActor
        func evaluate() {
            guard !resolved,
                  let currentWorkspaceManager = self.workspaceManager,
                  let currentTab = currentWorkspaceManager.selectedWorkspace,
                  let currentPanel = currentTab.browserPanel(for: panelId) else {
                return
            }
            guard self.isWebViewFocused(currentPanel) else { return }
            finish(with: true)
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: .browserDidBecomeFirstResponderWebView,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard notification.object as? WKWebView === panel.webView else { return }
            Task { @MainActor in evaluate() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidFocusSurface,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let surfaceId = notification.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID,
                  surfaceId == panelId else { return }
            Task { @MainActor in evaluate() }
        })
        panelsCancellable = workspace.$panels
            .map { _ in () }
            .sink { _ in
                Task { @MainActor in evaluate() }
            }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                guard !resolved else { return }
                let focused = (self.workspaceManager?.selectedWorkspace?.browserPanel(for: panelId)).map(self.isWebViewFocused) ?? false
                finish(with: focused)
            }
        }
        Task { @MainActor in evaluate() }
    }

    private func javaScriptLiteral(_ value: String?) -> String {
        guard let value else { return "null" }
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let arrayLiteral = String(data: data, encoding: .utf8),
              arrayLiteral.count >= 2 else {
            return "null"
        }
        return String(arrayLiteral.dropFirst().dropLast())
    }

    private func setupFocusedInputForGotoSplitUITest(panel: BrowserPanel) {
        let script = """
        (() => {
          const snapshot = () => {
            const active = document.activeElement;
            return {
              focused: false,
              id: "",
              secondaryId: "",
              secondaryCenterX: -1,
              secondaryCenterY: -1,
              activeId: active && typeof active.id === "string" ? active.id : "",
              activeTag: active && active.tagName ? active.tagName.toLowerCase() : "",
              trackerInstalled: !!window.__c11Focus,
              trackedStateId:
                window.__c11Focus && window.__c11Focus.target && typeof window.__c11Focus.target.id === "string"
                  ? window.__c11Focus.target.id
                  : "",
              readyState: String(document.readyState || "")
            };
          };
          const seed = () => {
            const ensureInput = (id, value) => {
              const existing = document.getElementById(id);
              const input = (existing && existing.tagName && existing.tagName.toLowerCase() === "input")
                ? existing
                : (() => {
                    const created = document.createElement("input");
                    created.id = id;
                    created.type = "text";
                    created.value = value;
                    return created;
                  })();
              input.autocapitalize = "off";
              input.autocomplete = "off";
              input.spellcheck = false;
              input.style.display = "block";
              input.style.width = "100%";
              input.style.margin = "0";
              input.style.padding = "8px 10px";
              input.style.border = "1px solid #5f6368";
              input.style.borderRadius = "6px";
              input.style.boxSizing = "border-box";
              input.style.fontSize = "14px";
              input.style.fontFamily = "system-ui, -apple-system, sans-serif";
              input.style.background = "white";
              input.style.color = "black";
              return input;
            };

            let container = document.getElementById("cmux-ui-test-focus-container");
            if (!container || !container.tagName || container.tagName.toLowerCase() !== "div") {
              container = document.createElement("div");
              container.id = "cmux-ui-test-focus-container";
              document.body.appendChild(container);
            }
            container.style.position = "fixed";
            container.style.left = "24px";
            container.style.top = "24px";
            container.style.width = "min(520px, calc(100vw - 48px))";
            container.style.display = "grid";
            container.style.rowGap = "12px";
            container.style.padding = "12px";
            container.style.background = "rgba(255,255,255,0.92)";
            container.style.border = "1px solid rgba(95,99,104,0.55)";
            container.style.borderRadius = "8px";
            container.style.boxShadow = "0 2px 10px rgba(0,0,0,0.2)";
            container.style.zIndex = "2147483647";

            const input = ensureInput("cmux-ui-test-focus-input", "cmux-ui-focus-primary");
            const secondaryInput = ensureInput("cmux-ui-test-focus-input-secondary", "cmux-ui-focus-secondary");
            if (input.parentElement !== container) {
              container.appendChild(input);
            }
            if (secondaryInput.parentElement !== container) {
              container.appendChild(secondaryInput);
            }

            input.focus({ preventScroll: true });
            if (typeof input.setSelectionRange === "function") {
              const end = input.value.length;
              input.setSelectionRange(end, end);
            }

            // C11H-377: this runs in c11's focus world, whose tracker saw the focus.

            const secondaryRect = secondaryInput.getBoundingClientRect();
            const viewportWidth = Math.max(Number(window.innerWidth) || 0, 1);
            const viewportHeight = Math.max(Number(window.innerHeight) || 0, 1);
            const secondaryCenterX = Math.min(
              0.98,
              Math.max(0.02, (secondaryRect.left + (secondaryRect.width / 2)) / viewportWidth)
            );
            const secondaryCenterY = Math.min(
              0.98,
              Math.max(0.02, (secondaryRect.top + (secondaryRect.height / 2)) / viewportHeight)
            );
            const active = document.activeElement;
            return {
              focused: active === input,
              id: input.id || "",
              secondaryId: secondaryInput.id || "",
              secondaryCenterX,
              secondaryCenterY,
              activeId: active && typeof active.id === "string" ? active.id : "",
              activeTag: active && active.tagName ? active.tagName.toLowerCase() : "",
              trackerInstalled: !!window.__c11Focus,
              trackedStateId:
                window.__c11Focus && window.__c11Focus.target && typeof window.__c11Focus.target.id === "string"
                  ? window.__c11Focus.target.id
                  : "",
              readyState: String(document.readyState || "")
            };
          };
          const ready = () =>
            !!window.__c11Focus &&
            String(document.readyState || "") === "complete";

          if (ready()) {
            try {
              return seed();
            } catch (_) {
              return snapshot();
            }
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
            const maybeFinish = () => {
              if (!ready()) return;
              try {
                finish(seed());
              } catch (_) {
                finish(snapshot());
              }
            };
            const addListener = (target, eventName, options) => {
              if (!target || typeof target.addEventListener !== "function") return;
              const handler = () => maybeFinish();
              target.addEventListener(eventName, handler, options);
              cleanups.push(() => target.removeEventListener(eventName, handler, options));
            };
            try {
              observer = new MutationObserver(() => maybeFinish());
              observer.observe(document.documentElement || document, {
                childList: true,
                subtree: true,
                attributes: true,
                characterData: true
              });
            } catch (_) {}
            addListener(document, "readystatechange", true);
            addListener(window, "load", true);
            const timeoutId = window.setTimeout(() => finish(snapshot()), 4000);
            cleanups.push(() => window.clearTimeout(timeoutId));
            maybeFinish();
          });
        })();
        """

        panel.webView.evaluateJavaScript(script, in: nil, in: BrowserFocusTracking.world) { [weak self] evaluated in
            guard let self else { return }
            let payload = (try? evaluated.get()) as? [String: Any]
            let focused = (payload?["focused"] as? Bool) ?? false
            let inputId = (payload?["id"] as? String) ?? ""
            let secondaryInputId = (payload?["secondaryId"] as? String) ?? ""
            let secondaryCenterX = (payload?["secondaryCenterX"] as? NSNumber)?.doubleValue ?? -1
            let secondaryCenterY = (payload?["secondaryCenterY"] as? NSNumber)?.doubleValue ?? -1
            let activeId = (payload?["activeId"] as? String) ?? ""
            let trackerInstalled = (payload?["trackerInstalled"] as? Bool) ?? false
            let trackedStateId = (payload?["trackedStateId"] as? String) ?? ""
            let readyState = (payload?["readyState"] as? String) ?? ""
            var secondaryClickOffsetX = -1.0
            var secondaryClickOffsetY = -1.0
            if let window = panel.webView.window {
                let webFrame = panel.webView.convert(panel.webView.bounds, to: nil)
                let contentHeight = Double(window.contentView?.bounds.height ?? 0)
                if webFrame.width > 1,
                   webFrame.height > 1,
                   contentHeight > 1,
                   secondaryCenterX > 0,
                   secondaryCenterX < 1,
                   secondaryCenterY > 0,
                   secondaryCenterY < 1 {
                    let xInContent = Double(webFrame.minX) + (secondaryCenterX * Double(webFrame.width))
                    let yFromTopInWeb = secondaryCenterY * Double(webFrame.height)
                    let yInContent = Double(webFrame.maxY) - yFromTopInWeb
                    let yFromTopInContent = contentHeight - yInContent
                    let titlebarHeight = max(0, Double(window.frame.height) - contentHeight)
                    secondaryClickOffsetX = xInContent
                    secondaryClickOffsetY = titlebarHeight + yFromTopInContent
                }
            }
            if focused,
               !inputId.isEmpty,
               !secondaryInputId.isEmpty,
               inputId == activeId,
               trackerInstalled,
               !trackedStateId.isEmpty,
               secondaryCenterX > 0,
               secondaryCenterX < 1,
               secondaryCenterY > 0,
               secondaryCenterY < 1,
               secondaryClickOffsetX > 0,
               secondaryClickOffsetY > 0 {
                self.writeGotoSplitTestData([
                    "webInputFocusSeeded": "true",
                    "webInputFocusElementId": inputId,
                    "webInputFocusSecondaryElementId": secondaryInputId,
                    "webInputFocusSecondaryCenterX": "\(secondaryCenterX)",
                    "webInputFocusSecondaryCenterY": "\(secondaryCenterY)",
                    "webInputFocusSecondaryClickOffsetX": "\(secondaryClickOffsetX)",
                    "webInputFocusSecondaryClickOffsetY": "\(secondaryClickOffsetY)",
                    "webInputFocusActiveElementId": activeId,
                    "webInputFocusTrackerInstalled": trackerInstalled ? "true" : "false",
                    "webInputFocusTrackedStateId": trackedStateId,
                    "webInputFocusReadyState": readyState
                ])
                return
            }
            self.writeGotoSplitTestData([
                "webInputFocusSeeded": "false",
                "setupError": "Timed out focusing page input for omnibar restore test"
            ])
        }
    }

    private func recordGotoSplitUITestActiveElement(panelId: UUID, keyPrefix: String) {
        guard let workspaceManager,
              let workspace = workspaceManager.selectedWorkspace,
              let panel = workspace.browserPanel(for: panelId) else {
            return
        }

        let expectedInputId = keyPrefix == "addressBarExit" ? gotoSplitUITestExpectedInputId() : nil
        let capture: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.evaluateGotoSplitUITestActiveElement(
                panel: panel,
                awaitingInputId: expectedInputId
            ) { snapshot in
                self.writeGotoSplitTestData([
                    "\(keyPrefix)TabId": panelId.uuidString,
                    "\(keyPrefix)ActiveElementId": snapshot["id"] ?? "",
                    "\(keyPrefix)ActiveElementTag": snapshot["tag"] ?? "",
                    "\(keyPrefix)ActiveElementType": snapshot["type"] ?? "",
                    "\(keyPrefix)ActiveElementEditable": snapshot["editable"] ?? "false",
                    "\(keyPrefix)TrackedFocusStateId": snapshot["trackedFocusStateId"] ?? "",
                    "\(keyPrefix)FocusTrackerInstalled": snapshot["focusTrackerInstalled"] ?? "false"
                ])
            }
        }

        if expectedInputId == nil {
            DispatchQueue.main.async {
                Task { @MainActor in capture() }
            }
        } else {
            Task { @MainActor in capture() }
        }
    }

    private func evaluateGotoSplitUITestActiveElement(
        panel: BrowserPanel,
        awaitingInputId: String? = nil,
        completion: @escaping ([String: String]) -> Void
    ) {
        let expectedInputIdLiteral = javaScriptLiteral(awaitingInputId)
        let script = """
        (() => {
          const expectedInputId = \(expectedInputIdLiteral);
          const snapshot = () => {
            try {
              const active = document.activeElement;
              if (!active) {
                return {
                  id: "",
                  tag: "",
                  type: "",
                  editable: "false",
                  trackedFocusStateId: "",
                  focusTrackerInstalled: !!window.__c11Focus ? "true" : "false"
                };
              }
              const tag = (active.tagName || "").toLowerCase();
              const type = (active.type || "").toLowerCase();
              const editable =
                !!active.isContentEditable ||
                tag === "textarea" ||
                (tag === "input" && type !== "hidden");
              return {
                id: typeof active.id === "string" ? active.id : "",
                tag,
                type,
                editable: editable ? "true" : "false",
                trackedFocusStateId:
                  window.__c11Focus && window.__c11Focus.target && typeof window.__c11Focus.target.id === "string"
                    ? window.__c11Focus.target.id
                    : "",
                focusTrackerInstalled:
                  !!window.__c11Focus ? "true" : "false"
              };
            } catch (_) {
              return {
                id: "",
                tag: "",
                type: "",
                editable: "false",
                trackedFocusStateId: "",
                focusTrackerInstalled: "false"
              };
            }
          };
          const matchesExpectation = (state) =>
            !expectedInputId || (typeof expectedInputId === "string" && state.id === expectedInputId);

          const initial = snapshot();
          if (matchesExpectation(initial)) {
            return initial;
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
            const maybeFinish = () => {
              const state = snapshot();
              if (matchesExpectation(state)) {
                finish(state);
              }
            };
            const addListener = (target, eventName, options) => {
              if (!target || typeof target.addEventListener !== "function") return;
              const handler = () => maybeFinish();
              target.addEventListener(eventName, handler, options);
              cleanups.push(() => target.removeEventListener(eventName, handler, options));
            };
            try {
              observer = new MutationObserver(() => maybeFinish());
              observer.observe(document.documentElement || document, {
                childList: true,
                subtree: true,
                attributes: true,
                characterData: true
              });
            } catch (_) {}
            addListener(document, "focusin", true);
            addListener(document, "focusout", true);
            addListener(document, "selectionchange", true);
            addListener(document, "readystatechange", true);
            addListener(window, "load", true);
            const timeoutId = window.setTimeout(() => finish(snapshot()), 1500);
            cleanups.push(() => window.clearTimeout(timeoutId));
            maybeFinish();
          });
        })();
        """

        panel.webView.evaluateJavaScript(script, in: nil, in: BrowserFocusTracking.world) { evaluated in
            let payload = (try? evaluated.get()) as? [String: Any]
            completion([
                "id": (payload?["id"] as? String) ?? "",
                "tag": (payload?["tag"] as? String) ?? "",
                "type": (payload?["type"] as? String) ?? "",
                "editable": (payload?["editable"] as? String) ?? "false",
                "trackedFocusStateId": (payload?["trackedFocusStateId"] as? String) ?? "",
                "focusTrackerInstalled": (payload?["focusTrackerInstalled"] as? String) ?? "false"
            ])
        }
    }

    private func gotoSplitUITestExpectedInputId() -> String? {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_GOTO_SPLIT_PATH"], !path.isEmpty else { return nil }
        return loadGotoSplitTestData(at: path)["webInputFocusElementId"]
    }

    private func recordGotoSplitMoveIfNeeded(direction: NavigationDirection) {
        guard isGotoSplitUITestRecordingEnabled() else { return }
        guard let workspaceManager, let workspace = workspaceManager.selectedWorkspace else { return }

        let directionValue: String
        switch direction {
        case .left:
            directionValue = "left"
        case .right:
            directionValue = "right"
        case .up:
            directionValue = "up"
        case .down:
            directionValue = "down"
        }

        var updates = gotoSplitFindStateSnapshot(for: workspace)
        updates["lastMoveDirection"] = directionValue
        writeGotoSplitTestData(updates)
    }

    private func recordGotoSplitSplitIfNeeded(direction: SplitDirection) {
        guard isGotoSplitUITestRecordingEnabled() else { return }
        guard let workspace = workspaceManager?.selectedWorkspace else { return }

        let directionValue: String
        switch direction {
        case .left:
            directionValue = "left"
        case .right:
            directionValue = "right"
        case .up:
            directionValue = "up"
        case .down:
            directionValue = "down"
        }

        var updates = gotoSplitFindStateSnapshot(for: workspace)
        updates["lastSplitDirection"] = directionValue
        updates["areaCountAfterSplit"] = String(workspace.bonsplitController.allPaneIds.count)
        writeGotoSplitTestData(updates)
    }

    private func recordGotoSplitZoomIfNeeded() {
        guard isGotoSplitUITestRecordingEnabled() else { return }
        guard let workspace = workspaceManager?.selectedWorkspace else { return }

        func snapshot(for workspace: Workspace) -> ([String: String], Bool) {
            let browserPanel = workspace.panels.values.compactMap { $0 as? BrowserPanel }.first
            let otherTerminal = workspace.panels.values.compactMap { $0 as? TerminalPanel }.first
            let browserSnapshot = browserPanel.flatMap {
                BrowserWindowPortalRegistry.debugSnapshot(for: $0.webView)
            }

            var updates = self.gotoSplitFindStateSnapshot(for: workspace)
            updates["splitZoomedAfterToggle"] = workspace.bonsplitController.isSplitZoomed ? "true" : "false"
            updates["zoomedAreaIdAfterToggle"] = workspace.bonsplitController.zoomedPaneId?.description ?? ""
            updates["browserTabIdAfterToggle"] = browserPanel?.id.uuidString ?? ""
            updates["browserContainerHiddenAfterToggle"] = browserSnapshot.map { $0.containerHidden ? "true" : "false" } ?? ""
            updates["browserVisibleFlagAfterToggle"] = browserSnapshot.map { $0.visibleInUI ? "true" : "false" } ?? ""
            updates["browserFrameAfterToggle"] = browserSnapshot.map {
                String(
                    format: "%.1f,%.1f %.1fx%.1f",
                    $0.frameInWindow.origin.x,
                    $0.frameInWindow.origin.y,
                    $0.frameInWindow.size.width,
                    $0.frameInWindow.size.height
                )
            } ?? ""
            updates["otherTerminalTabIdAfterToggle"] = otherTerminal?.id.uuidString ?? ""
            updates["otherTerminalHostHiddenAfterToggle"] = otherTerminal.map { $0.hostedView.isHidden ? "true" : "false" } ?? ""
            updates["otherTerminalVisibleFlagAfterToggle"] = otherTerminal.map { $0.hostedView.debugPortalVisibleInUI ? "true" : "false" } ?? ""
            updates["otherTerminalFrameAfterToggle"] = otherTerminal.map {
                let frame = $0.hostedView.debugPortalFrameInWindow
                return String(
                    format: "%.1f,%.1f %.1fx%.1f",
                    frame.origin.x,
                    frame.origin.y,
                    frame.size.width,
                    frame.size.height
                )
            } ?? ""

            let settled: Bool = {
                if workspace.bonsplitController.isSplitZoomed {
                    if let focusedPanelId = workspace.focusedPanelId,
                       workspace.terminalPanel(for: focusedPanelId) != nil {
                        guard let browserSnapshot else { return false }
                        return browserSnapshot.containerHidden && !browserSnapshot.visibleInUI
                    }
                    guard let otherTerminal else { return true }
                    return otherTerminal.hostedView.isHidden && !otherTerminal.hostedView.debugPortalVisibleInUI
                }
                let browserRestored = browserSnapshot.map { !$0.containerHidden && $0.visibleInUI } ?? true
                let terminalRestored = otherTerminal.map {
                    !$0.hostedView.isHidden && $0.hostedView.debugPortalVisibleInUI
                } ?? true
                return browserRestored && terminalRestored
            }()

            return (updates, settled)
        }

        var resolved = false
        var observers: [NSObjectProtocol] = []
        var panelsCancellable: AnyCancellable?

        func cleanup() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            panelsCancellable?.cancel()
            panelsCancellable = nil
        }

        @MainActor
        func finish(with updates: [String: String]) {
            guard !resolved else { return }
            resolved = true
            cleanup()
            self.writeGotoSplitTestData(updates)
        }

        @MainActor
        func evaluate() {
            guard !resolved, let currentWorkspace = self.workspaceManager?.selectedWorkspace else { return }
            let (updates, settled) = snapshot(for: currentWorkspace)
            guard settled else { return }
            finish(with: updates)
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in evaluate() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .terminalSurfaceHostedViewDidMoveToWindow,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in evaluate() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in evaluate() }
        })
        panelsCancellable = workspace.$panels
            .map { _ in () }
            .sink { _ in
                Task { @MainActor in evaluate() }
            }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                guard !resolved, let currentWorkspace = self.workspaceManager?.selectedWorkspace else { return }
                finish(with: snapshot(for: currentWorkspace).0)
            }
        }
        Task { @MainActor in evaluate() }
    }

    private func writeGotoSplitTestData(_ updates: [String: String]) {
        guard let path = gotoSplitUITestDataPath() else { return }
        var payload = loadGotoSplitTestData(at: path)
        for (key, value) in updates {
            payload[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func loadGotoSplitTestData(at path: String) -> [String: String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return object
    }

    private func setupMultiWindowNotificationsUITestIfNeeded() {
        guard !didSetupMultiWindowNotificationsUITest else { return }
        didSetupMultiWindowNotificationsUITest = true

        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_MULTI_WINDOW_NOTIF_SETUP"] == "1" else { return }
        guard let path = env["CMUX_UI_TEST_MULTI_WINDOW_NOTIF_PATH"], !path.isEmpty else { return }

        try? FileManager.default.removeItem(atPath: path)

        func waitForContexts(minCount: Int, _ completion: @escaping () -> Void) {
            let isReady = {
                self.mainWindowContexts.count >= minCount &&
                    self.mainWindowContexts.values.allSatisfy { $0.window != nil }
            }
            guard !isReady() else {
                completion()
                return
            }

            var resolved = false
            var observer: NSObjectProtocol?
            let finish = {
                guard !resolved else { return }
                resolved = true
                if let observer {
                    NotificationCenter.default.removeObserver(observer)
                }
                completion()
            }
            observer = NotificationCenter.default.addObserver(
                forName: .mainWindowContextsDidChange,
                object: self,
                queue: .main
            ) { _ in
                if isReady() {
                    finish()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) {
                if isReady() {
                    finish()
                } else if let observer, !resolved {
                    NotificationCenter.default.removeObserver(observer)
                }
            }
        }

        func waitForSurfaceId(
            on workspaceManager: WorkspaceManager,
            workspaceId watchedWorkspaceId: UUID,
            timeout: TimeInterval = 8.0,
            _ completion: @escaping (UUID) -> Void
        ) {
            func resolvedSurfaceId() -> UUID? {
                if let surfaceId = workspaceManager.focusedPanelId(for: watchedWorkspaceId) {
                    return surfaceId
                }

                guard let workspace = workspaceManager.workspaces.first(where: { $0.id == watchedWorkspaceId }) else {
                    return nil
                }

                if let terminalPanelId = workspace.focusedTerminalPanel?.id {
                    return terminalPanelId
                }

                if let terminalPanelId = workspace.terminalPanelForConfigInheritance()?.id {
                    return terminalPanelId
                }

                return workspace.panels.values
                    .compactMap { ($0 as? TerminalPanel)?.id }
                    .sorted(by: { $0.uuidString < $1.uuidString })
                    .first
            }

            if let surfaceId = resolvedSurfaceId() {
                completion(surfaceId)
                return
            }

            var resolved = false
            var focusObserver: NSObjectProtocol?
            var surfaceReadyObserver: NSObjectProtocol?
            var workspacesCancellable: AnyCancellable?
            var panelsCancellable: AnyCancellable?
            var observedWorkspaceId: UUID?

            func cleanup() {
                if let focusObserver {
                    NotificationCenter.default.removeObserver(focusObserver)
                }
                if let surfaceReadyObserver {
                    NotificationCenter.default.removeObserver(surfaceReadyObserver)
                }
                workspacesCancellable?.cancel()
                panelsCancellable?.cancel()
            }

            func attemptResolve() {
                guard !resolved else { return }
                if let workspace = workspaceManager.workspaces.first(where: { $0.id == watchedWorkspaceId }),
                   observedWorkspaceId != workspace.id {
                    observedWorkspaceId = workspace.id
                    panelsCancellable?.cancel()
                    panelsCancellable = workspace.$panels
                        .map { _ in () }
                        .sink { _ in attemptResolve() }
                }
                if let surfaceId = resolvedSurfaceId() {
                    resolved = true
                    cleanup()
                    completion(surfaceId)
                }
            }

            workspacesCancellable = workspaceManager.$workspaces
                .map { _ in () }
                .sink { _ in attemptResolve() }
            focusObserver = NotificationCenter.default.addObserver(
                forName: .ghosttyDidFocusSurface,
                object: nil,
                queue: .main
            ) { note in
                guard let candidateWorkspaceId = note.userInfo?[GhosttyNotificationKey.workspaceId] as? UUID,
                      candidateWorkspaceId == watchedWorkspaceId else { return }
                attemptResolve()
            }
            surfaceReadyObserver = NotificationCenter.default.addObserver(
                forName: .terminalSurfaceDidBecomeReady,
                object: nil,
                queue: .main
            ) { note in
                guard let workspaceId = note.userInfo?["workspaceId"] as? UUID,
                      workspaceId == watchedWorkspaceId else { return }
                attemptResolve()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                if !resolved {
                    cleanup()
                }
            }
            attemptResolve()
        }

        waitForContexts(minCount: 1) { [weak self] in
            guard let self else { return }
            guard let window1 = self.mainWindowContexts.values.first else { return }
            guard let workspaceId1 = window1.workspaceManager.selectedWorkspaceId ?? window1.workspaceManager.workspaces.first?.id else { return }

            // Create a second main terminal window.
            self.openNewMainWindow(nil)

            waitForContexts(minCount: 2) { [weak self] in
                guard let self else { return }
                let contexts = Array(self.mainWindowContexts.values)
                guard let window2 = contexts.first(where: { $0.windowId != window1.windowId }) else { return }
                guard let workspaceId2 = window2.workspaceManager.selectedWorkspaceId ?? window2.workspaceManager.workspaces.first?.id else { return }
                waitForSurfaceId(on: window1.workspaceManager, workspaceId: workspaceId1) { [weak self] surfaceId1 in
                    guard let self else { return }
                    waitForSurfaceId(on: window2.workspaceManager, workspaceId: workspaceId2) { [weak self] surfaceId2 in
                    guard let self else { return }
                    guard let store = self.notificationStore else { return }

                    // Ensure the target window is currently showing the Notifications overlay,
                    // so opening a notification must switch it back to the terminal UI.
                    window2.sidebarSelectionState.selection = .notifications

                    // Create notifications for both windows. Ensure W2 isn't suppressed just because it's focused.
                    let prevOverride = AppFocusState.overrideIsFocused
                    AppFocusState.overrideIsFocused = false
                    store.addNotification(workspaceId: workspaceId2, surfaceId: nil, title: "W2", subtitle: "multiwindow", body: "")
                    AppFocusState.overrideIsFocused = prevOverride

                    // Insert after W2 so it becomes "latest unread" (first in list).
                    store.addNotification(workspaceId: workspaceId1, surfaceId: nil, title: "W1", subtitle: "multiwindow", body: "")

                    let notif1 = store.notifications.first(where: { $0.workspaceId == workspaceId1 && $0.title == "W1" })
                    let notif2 = store.notifications.first(where: { $0.workspaceId == workspaceId2 && $0.title == "W2" })

                    self.writeMultiWindowNotificationTestData([
                        "window1Id": window1.windowId.uuidString,
                        "window2Id": window2.windowId.uuidString,
                        "window2InitialSidebarSelection": "notifications",
                        "workspaceId1": workspaceId1.uuidString,
                        "workspaceId2": workspaceId2.uuidString,
                        "tabId1": surfaceId1.uuidString,
                        "tabId2": surfaceId2.uuidString,
                        "notifId1": notif1?.id.uuidString ?? "",
                        "notifId2": notif2?.id.uuidString ?? "",
                        "expectedLatestWindowId": window1.windowId.uuidString,
                        "expectedLatestWorkspaceId": workspaceId1.uuidString,
                    ], at: path)
                    self.prepareMultiWindowNotificationSourceTerminalIfNeeded(
                        at: path,
                        windowId: window1.windowId,
                        workspaceManager: window1.workspaceManager,
                        workspaceId: workspaceId1,
                        surfaceId: surfaceId1
                    )
                    self.publishMultiWindowNotificationSocketStateIfNeeded(at: path)
                }
                }
            }
        }
    }

    private func prepareMultiWindowNotificationSourceTerminalIfNeeded(
        at path: String,
        windowId: UUID,
        workspaceManager: WorkspaceManager,
        workspaceId watchedWorkspaceId: UUID,
        surfaceId: UUID
    ) {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_NOTIFY_SOURCE_TERMINAL_READY"] == "1" else { return }

        writeMultiWindowNotificationTestData([
            "sourceTerminalReady": "pending",
            "sourceTerminalFocusFailure": "",
        ], at: path)

        let deadline = Date().addingTimeInterval(8.0)

        func publish(ready: Bool, failure: String = "") {
            writeMultiWindowNotificationTestData([
                "sourceTerminalReady": ready ? "1" : "0",
                "sourceTerminalFocusFailure": failure,
            ], at: path)
        }

        var resolved = false
        var observers: [NSObjectProtocol] = []
        var selectedWorkspaceCancellable: AnyCancellable?
        var panelsCancellable: AnyCancellable?

        func cleanup() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            selectedWorkspaceCancellable?.cancel()
            panelsCancellable?.cancel()
        }

        func attemptFocus() {
            guard !resolved else { return }
            guard let workspace = workspaceManager.workspaces.first(where: { $0.id == watchedWorkspaceId }) else {
                resolved = true
                cleanup()
                publish(ready: false, failure: "workspace_missing")
                return
            }
            panelsCancellable?.cancel()
            panelsCancellable = workspace.$panels
                .map { _ in () }
                .sink { _ in attemptFocus() }
            guard let terminalPanel = workspace.terminalPanel(for: surfaceId) else {
                resolved = true
                cleanup()
                publish(ready: false, failure: "terminal_missing")
                return
            }

            let isWindowFrontmost = {
                guard let window = self.mainWindow(for: windowId) else { return false }
                return NSApp.keyWindow === window || NSApp.mainWindow === window
            }()
            if isWindowFrontmost && terminalPanel.hostedView.isSurfaceViewFirstResponder() {
                resolved = true
                cleanup()
                publish(ready: true)
                return
            }

            guard Date() < deadline else {
                resolved = true
                cleanup()
                publish(
                    ready: false,
                    failure: isWindowFrontmost ? "terminal_not_first_responder" : "window_not_frontmost"
                )
                return
            }

            _ = self.focusMainWindow(windowId: windowId)
            if let ws = workspaceManager.workspaces.first(where: { $0.id == watchedWorkspaceId }) {
                workspaceManager.selectWorkspace(ws)
                workspaceManager.focusSurface(workspaceId: watchedWorkspaceId, surfaceId: surfaceId)
            }
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: .mainWindowContextsDidChange,
            object: self,
            queue: .main
        ) { _ in
            attemptFocus()
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidBecomeFirstResponderSurface,
            object: nil,
            queue: .main
        ) { note in
            guard let candidateWorkspaceId = note.userInfo?[GhosttyNotificationKey.workspaceId] as? UUID,
                  let candidateSurfaceId = note.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID,
                  candidateWorkspaceId == watchedWorkspaceId,
                  candidateSurfaceId == surfaceId else { return }
            attemptFocus()
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidFocusSurface,
            object: nil,
            queue: .main
        ) { note in
            guard let candidateWorkspaceId = note.userInfo?[GhosttyNotificationKey.workspaceId] as? UUID,
                  let candidateSurfaceId = note.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID,
                  candidateWorkspaceId == watchedWorkspaceId,
                  candidateSurfaceId == surfaceId else { return }
            attemptFocus()
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: nil,
            queue: .main
        ) { note in
            guard let workspaceId = note.userInfo?["workspaceId"] as? UUID,
                  let readySurfaceId = note.userInfo?["surfaceId"] as? UUID,
                  workspaceId == watchedWorkspaceId,
                  readySurfaceId == surfaceId else { return }
            attemptFocus()
        })
        selectedWorkspaceCancellable = workspaceManager.$storedSelectedWorkspaceId
            .map { _ in () }
            .sink { _ in attemptFocus() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) {
            if !resolved {
                attemptFocus()
            }
        }
        attemptFocus()
    }

    private func publishMultiWindowNotificationSocketStateIfNeeded(at path: String) {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_SOCKET_SANITY"] == "1" else { return }

        guard let config = socketListenerConfigurationIfEnabled() else {
            writeMultiWindowNotificationTestData([
                "socketExpectedPath": c11Env("C11_SOCKET_PATH", in: env) ?? "",
                "socketMode": "off",
                "socketReady": "0",
                "socketPingResponse": "",
                "socketIsRunning": "0",
                "socketAcceptLoopAlive": "0",
                "socketPathMatches": "0",
                "socketPathExists": "0",
                "socketFailureSignals": "socket_disabled",
            ], at: path)
            return
        }

        writeMultiWindowNotificationTestData([
            "socketExpectedPath": config.path,
            "socketMode": config.mode.rawValue,
            "socketReady": "pending",
            "socketPingResponse": "",
        ], at: path)

        let socketPath = config.path
        let socketMode = config.mode.rawValue
        var observer: NSObjectProtocol?
        var timeoutWorkItem: DispatchWorkItem?

        func publishCurrentState(isTimedOut: Bool) {
            let health = TerminalController.shared.socketListenerHealth(expectedSocketPath: socketPath)
            let dataPath = path
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let pingResponse = health.isHealthy
                    ? TerminalController.probeSocketCommand("ping", at: socketPath, timeout: 1.0)
                    : nil
                let isReady = health.isHealthy && pingResponse == "PONG"
                let failureSignals = {
                    var signals = health.failureSignals
                    if health.isHealthy && pingResponse != "PONG" {
                        signals.append("ping_timeout")
                    }
                    return signals.joined(separator: ",")
                }()

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.writeMultiWindowNotificationTestData([
                        "socketExpectedPath": socketPath,
                        "socketMode": socketMode,
                        "socketReady": isReady ? "1" : (isTimedOut ? "0" : "pending"),
                        "socketPingResponse": pingResponse ?? "",
                        "socketIsRunning": health.isRunning ? "1" : "0",
                        "socketAcceptLoopAlive": health.acceptLoopAlive ? "1" : "0",
                        "socketPathMatches": health.socketPathMatches ? "1" : "0",
                        "socketPathExists": health.socketPathExists ? "1" : "0",
                        "socketFailureSignals": failureSignals,
                    ], at: dataPath)
                    guard isReady || isTimedOut else { return }
                    timeoutWorkItem?.cancel()
                    if let observer {
                        NotificationCenter.default.removeObserver(observer)
                    }
                }
            }
        }

        observer = NotificationCenter.default.addObserver(
            forName: .socketListenerDidStart,
            object: TerminalController.shared,
            queue: .main
        ) { notification in
            let startedPath = notification.userInfo?["path"] as? String
            guard startedPath == socketPath else { return }
            publishCurrentState(isTimedOut: false)
        }

        let timeout = DispatchWorkItem {
            publishCurrentState(isTimedOut: true)
        }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 20.0, execute: timeout)

        restartSocketListenerIfEnabled(source: "uiTest.multiWindowNotifications.setup")
        publishCurrentState(isTimedOut: false)
    }

    private func writeMultiWindowNotificationTestData(_ updates: [String: String], at path: String) {
        var payload = loadMultiWindowNotificationTestData(at: path)
        for (key, value) in updates {
            payload[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func loadMultiWindowNotificationTestData(at path: String) -> [String: String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return object
    }

    private func recordMultiWindowNotificationFocusIfNeeded(
        windowId: UUID,
        workspaceId: UUID,
        surfaceId: UUID?,
        sidebarSelection: SidebarSelection
    ) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_MULTI_WINDOW_NOTIF_PATH"], !path.isEmpty else { return }
        let sidebarSelectionString: String = {
            switch sidebarSelection {
            case .tabs: return "tabs"
            case .notifications: return "notifications"
            }
        }()
        writeMultiWindowNotificationTestData([
            "focusToken": UUID().uuidString,
            "focusedWindowId": windowId.uuidString,
            "focusedWorkspaceId": workspaceId.uuidString,
            "focusedTabId": surfaceId?.uuidString ?? "",
            "focusedSidebarSelection": sidebarSelectionString,
        ], at: path)
    }
#endif

    func attachUpdateAccessory(to window: NSWindow) {
        titlebarAccessoryController.start()
        titlebarAccessoryController.attach(to: window)
    }

    func applyWindowDecorations(to window: NSWindow) {
        windowDecorationsController.apply(to: window)
    }

    func toggleNotificationsPopover(animated: Bool = true, anchorView: NSView? = nil) {
        titlebarAccessoryController.toggleNotificationsPopover(animated: animated, anchorView: anchorView)
    }

    @discardableResult
    func dismissNotificationsPopoverIfShown() -> Bool {
        titlebarAccessoryController.dismissNotificationsPopoverIfShown()
    }

    func isNotificationsPopoverShown() -> Bool {
        titlebarAccessoryController.isNotificationsPopoverShown()
    }

    /// Menu/shortcut admission reads only the resident immutable projections.
    var hasJournalAttention: Bool {
        FeedProjectionBridge.shared.snapshot().openAskCount > 0
    }

    /// UI entry points clear a reentrant browser socket frame's context. They
    /// are never exposed by the socket dispatcher; socket debug paths use the
    /// ordinary gated functions below.
    func operatorJumpToLatestUnread() {
        SocketCommandContext.withContext(nil) { jumpToLatestUnread() }
    }

    /// C11H-261: the sidebar's Done button opens the oldest finished agent's
    /// notification. The open marks it read once its panel has focus (the
    /// same `markReadIfFocused` path Waiting uses), so the Done count drops.
    func operatorJumpToOldestDone() {
        guard let notification = TerminalNotificationStore.shared.oldestDoneNotification() else { return }
        operatorOpenNotification(
            workspaceId: notification.workspaceId,
            surfaceId: notification.surfaceId,
            notificationId: notification.id
        )
    }

    @discardableResult
    func operatorOpenNotification(workspaceId: UUID, surfaceId: UUID?, notificationId: UUID?) -> Bool {
        SocketCommandContext.withContext(nil) {
            openNotification(workspaceId: workspaceId, surfaceId: surfaceId, notificationId: notificationId)
        }
    }

    /// The Feed quick view's Return key is the operator's own action, so it clears any
    /// reentrant socket context and switches workspaces like the other jump paths.
    @discardableResult
    func operatorOpenAttentionTarget(_ target: AttentionOrder.Target) -> Bool {
        SocketCommandContext.withContext(nil) {
            openAttentionTarget(target, notificationID: nil, cause: "jump", notifiesFailure: true)
        }
    }

    /// A Flagged button: the next flag of its kind (`""` is the generic flag),
    /// chosen at click time in the operator's jump order (C11H-262).
    func operatorJumpToFlag(kindID: String) {
        SocketCommandContext.withContext(nil) {
            let flags = PanelAttentionIndex.shared.oldestFlags
                .filter { ($0.flagKind?.id ?? "") == kindID }
                .map { AttentionOrder.Candidate(target: .init(workspaceID: $0.workspaceId, panelID: $0.surfaceId),
                                                notificationID: nil) }
            let ordered = AttentionOrder.arranged(flags, order: .current(), at: attentionJumpPosition())
            var lastFailure: OperatorJumpOutcome?
            let opened = AttentionOrder.openFirst(ordered) { candidate in
                let outcome = openAttentionTargetOutcome(candidate.target, notificationID: nil)
                if outcome != .opened { lastFailure = outcome }
                return outcome == .opened
            }
            if opened == nil { noticeFailedAttentionWalk(lastFailure) }
        }
    }

    /// The key main window's selected workspace and its focused panel.
    private func attentionJumpPosition() -> AttentionOrder.Position {
        guard let manager = synchronizeActiveMainWindowContext(),
              let workspaceID = manager.selectedWorkspaceId else { return .nowhere }
        return .init(workspaceID: workspaceID, panelID: manager.focusedPanelId(for: workspaceID))
    }

    func jumpToLatestUnread() {
        guard let notificationStore else { return }
#if DEBUG
        if ProcessInfo.processInfo.environment["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
            writeJumpUnreadTestData([
                "jumpUnreadInvoked": "1",
                "jumpUnreadNotificationCount": String(notificationStore.notifications.count),
            ])
        }
#endif
        let candidates = AttentionOrder.arranged(
            AttentionOrder.candidates(
                rows: FeedProjectionBridge.shared.snapshot().attentionRows,
                unreadTail: notificationStore.attentionUnreadTail
            ),
            order: .current(),
            at: attentionJumpPosition()
        )
        var lastFailure: OperatorJumpOutcome?
        let opened = AttentionOrder.openFirst(candidates) { candidate in
            if let id = candidate.notificationID {
                guard let notification = notificationStore.notifications.first(where: { $0.id == id }),
                      !notification.isRead, notificationStore.isSignalEligible(notification) else { return false }
            }
            let outcome = openAttentionTargetOutcome(candidate.target, notificationID: candidate.notificationID)
            if outcome != .opened { lastFailure = outcome }
            return outcome == .opened
        }
        if opened == nil { noticeFailedAttentionWalk(lastFailure) }
    }

    static func installWindowResponderSwizzlesForTesting() {
        _ = didInstallWindowKeyEquivalentSwizzle
        _ = didInstallWindowFirstResponderSwizzle
        _ = didInstallWindowSendEventSwizzle
    }

#if DEBUG
    static func setWindowFirstResponderGuardTesting(currentEvent: NSEvent?, hitView: NSView?) {
        cmuxFirstResponderGuardCurrentEventOverride = currentEvent
        cmuxFirstResponderGuardHitViewOverride = hitView
    }

    static func clearWindowFirstResponderGuardTesting() {
        cmuxFirstResponderGuardCurrentEventOverride = nil
        cmuxFirstResponderGuardHitViewOverride = nil
    }
#endif

    private func installWindowResponderSwizzles() {
        _ = Self.didInstallApplicationSendEventSwizzle
        _ = Self.didInstallWindowKeyEquivalentSwizzle
        _ = Self.didInstallWindowFirstResponderSwizzle
        _ = Self.didInstallWindowSendEventSwizzle
    }

    /// A mouse's side buttons go back and forward in the browser or markdown
    /// panel under the pointer (else the focused one), whichever view the
    /// pointer is over. Popup windows fall through to `CmuxWebView`.
    private func installHistoryMouseButtonMonitor() {
        historyMouseButtonMonitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown]) { [weak self] event in
            guard let self,
                  let direction = PanelHistoryDirection.mouseButton(event),
                  let window = event.window,
                  NSApp.modalWindow == nil,
                  window.attachedSheet == nil,
                  let manager = self.contextForMainWindow(window)?.workspaceManager,
                  !manager.hasActivePaneInteraction,
                  !manager.hasActiveWorkspaceCloseInteraction else { return event }
            let pointer = self.historyPointerHit(at: event.locationInWindow, in: window)
            guard manager.navigatePanelHistory(direction, pointer: pointer, preferPointer: true) else {
                return event
            }
#if DEBUG
            dlog("history.mouseButton button=\(event.buttonNumber) direction=\(direction) pointer=\(pointer)")
#endif
            return nil
        }
    }

    /// The browser or markdown web view at a window point.
    private func historyPointerHit(at windowPoint: NSPoint, in window: NSWindow) -> PanelHistoryPointer {
        if let hit = BrowserWindowPortalRegistry.browserHitAtWindowPoint(windowPoint, in: window) {
            return hit.veiled ? .veiled : .webView(hit.webView)
        }
        // Markdown renderers are not portal-hosted; find them by hit test.
        // The frame view has no superview, so it takes window coordinates.
        let root = window.contentView?.superview ?? window.contentView
        var view = root?.hitTest(windowPoint)
        while let current = view, !(current is WKWebView) { view = current.superview }
        return (view as? WKWebView).map { .webView($0) } ?? .none
    }

    /// What the idle pointer rests on, for a ⌘[ typed elsewhere: only when this
    /// window is the topmost window under it.
    private func historyPointerUnderMouse(in window: NSWindow) -> PanelHistoryPointer {
        let screenPoint = NSEvent.mouseLocation
        guard NSWindow.windowNumber(at: screenPoint, belowWindowWithWindowNumber: 0) == window.windowNumber else {
            return .none
        }
        return historyPointerHit(at: window.convertPoint(fromScreen: screenPoint), in: window)
    }

    /// A docked Web Inspector (or any web view that is not a panel's page)
    /// owns ⌘[ / ⌘] while it has focus, e.g. outdent in its editors.
    private func firstResponderIsForeignWebView() -> Bool {
        var view = NSApp.keyWindow?.firstResponder as? NSView
        while let current = view, !(current is WKWebView) { view = current.superview }
        guard let webView = view else { return false }
        return !(webView is CmuxWebView || webView is MarkdownWKWebView)
    }

    private func installShortcutMonitor() {
        // Local monitor only receives events when app is active (not global)
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            // The outside-link prompt owns its keys while it is key (C11-565):
            // no app shortcut runs from it, and its Escape key-up is never consumed.
            if event.window is ExternalPanelLinkWindow { return event }
            if event.type == .keyDown {
#if DEBUG
                let phaseTotalStart = ProcessInfo.processInfo.systemUptime
                let preludeStart = ProcessInfo.processInfo.systemUptime
                var preludeMs: Double = 0
                var shortcutMs: Double = 0
                CmuxTypingTiming.logEventDelay(path: "appMonitor", event: event)
                let shortcutMonitorTraceEnabled =
                    ProcessInfo.processInfo.environment["CMUX_SHORTCUT_MONITOR_TRACE"] == "1"
                    || UserDefaults.standard.bool(forKey: "cmuxShortcutMonitorTrace")
                if shortcutMonitorTraceEnabled {
                    let frType = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
                    dlog(
                        "monitor.keyDown: \(NSWindow.keyDescription(event)) fr=\(frType) addrBarId=\(self.browserAddressBarFocusedPanelId?.uuidString.prefix(8) ?? "nil") \(self.debugShortcutRouteSnapshot(event: event))"
                    )
                }
                if let probeKind = self.developerToolsShortcutProbeKind(event: event) {
                    self.logDeveloperToolsShortcutSnapshot(phase: "monitor.pre.\(probeKind)", event: event)
                }
                preludeMs = (ProcessInfo.processInfo.systemUptime - preludeStart) * 1000.0
                let shortcutTimingStart = CmuxTypingTiming.start()
#endif
                let shortcutStart = ProcessInfo.processInfo.systemUptime
                let handledByShortcut = self.handleCustomShortcut(event: event, operatorIntent: true)
#if DEBUG
                shortcutMs = (ProcessInfo.processInfo.systemUptime - shortcutStart) * 1000.0
                CmuxTypingTiming.logDuration(
                    path: "appMonitor.handleCustomShortcut",
                    startedAt: shortcutTimingStart,
                    event: event,
                    extra: "handled=\(handledByShortcut ? 1 : 0)"
                )
                let shortcutElapsedMs = (ProcessInfo.processInfo.systemUptime - shortcutStart) * 1000.0
                self.logSlowShortcutMonitorLatencyIfNeeded(
                    event: event,
                    handledByShortcut: handledByShortcut,
                    elapsedMs: shortcutElapsedMs
                )
                let totalMs = (ProcessInfo.processInfo.systemUptime - phaseTotalStart) * 1000.0
                CmuxTypingTiming.logBreakdown(
                    path: "appMonitor.phase",
                    totalMs: totalMs,
                    event: event,
                    thresholdMs: 0.75,
                    parts: [
                        ("preludeMs", preludeMs),
                        ("shortcutMs", shortcutMs),
                    ],
                    extra: "handled=\(handledByShortcut ? 1 : 0)"
                )
#endif
                if handledByShortcut {
#if DEBUG
                    dlog("  → consumed by handleCustomShortcut")
#endif
                    return nil // Consume the event
                }
                return event // Pass through
            }
            self.handleBrowserOmnibarSelectionRepeatLifecycleEvent(event)
            if self.clearEscapeSuppressionForKeyUp(event: event, consumeIfSuppressed: true) {
                return nil
            }
            return event
        }
    }

    private func installShortcutDefaultsObserver() {
        guard shortcutDefaultsObserver == nil else { return }
        shortcutDefaultsObserver = NotificationCenter.default.addObserver(
            forName: KeyboardShortcutSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.scheduleSplitButtonTooltipRefreshAcrossWorkspaces()
        }
    }

    /// Coalesce shortcut-default changes and refresh on the next runloop turn to
    /// avoid mutating Bonsplit/SwiftUI-observed state during an active update pass.
    private func scheduleSplitButtonTooltipRefreshAcrossWorkspaces() {
        guard !splitButtonTooltipRefreshScheduled else { return }
        splitButtonTooltipRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.splitButtonTooltipRefreshScheduled = false
            self.refreshSplitButtonTooltipsAcrossWorkspaces()
        }
    }

    private func refreshSplitButtonTooltipsAcrossWorkspaces() {
        var refreshedManagers: Set<ObjectIdentifier> = []
        if let manager = workspaceManager {
            manager.refreshSplitButtonTooltips()
            refreshedManagers.insert(ObjectIdentifier(manager))
        }
        for context in mainWindowContexts.values {
            let manager = context.workspaceManager
            let identifier = ObjectIdentifier(manager)
            guard refreshedManagers.insert(identifier).inserted else { continue }
            manager.refreshSplitButtonTooltips()
        }
    }

    private func installGhosttyConfigObserver() {
        guard ghosttyConfigObserver == nil else { return }
        ghosttyConfigObserver = NotificationCenter.default.addObserver(
            forName: .ghosttyConfigDidReload,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshGhosttyGotoSplitShortcuts()
        }
    }

    private func refreshGhosttyGotoSplitShortcuts() {
        guard let config = GhosttyApp.shared.config else {
            ghosttyGotoSplitLeftShortcut = nil
            ghosttyGotoSplitRightShortcut = nil
            ghosttyGotoSplitUpShortcut = nil
            ghosttyGotoSplitDownShortcut = nil
            return
        }

        ghosttyGotoSplitLeftShortcut = storedShortcutFromGhosttyTrigger(
            ghostty_config_trigger(config, "goto_split:left", UInt("goto_split:left".utf8.count))
        )
        ghosttyGotoSplitRightShortcut = storedShortcutFromGhosttyTrigger(
            ghostty_config_trigger(config, "goto_split:right", UInt("goto_split:right".utf8.count))
        )
        ghosttyGotoSplitUpShortcut = storedShortcutFromGhosttyTrigger(
            ghostty_config_trigger(config, "goto_split:up", UInt("goto_split:up".utf8.count))
        )
        ghosttyGotoSplitDownShortcut = storedShortcutFromGhosttyTrigger(
            ghostty_config_trigger(config, "goto_split:down", UInt("goto_split:down".utf8.count))
        )
    }

    private func storedShortcutFromGhosttyTrigger(_ trigger: ghostty_input_trigger_s) -> StoredShortcut? {
        let key: String
        switch trigger.tag {
        case GHOSTTY_TRIGGER_PHYSICAL:
            switch trigger.key.physical {
            case GHOSTTY_KEY_ARROW_LEFT:
                key = "←"
            case GHOSTTY_KEY_ARROW_RIGHT:
                key = "→"
            case GHOSTTY_KEY_ARROW_UP:
                key = "↑"
            case GHOSTTY_KEY_ARROW_DOWN:
                key = "↓"
            case GHOSTTY_KEY_A: key = "a"
            case GHOSTTY_KEY_B: key = "b"
            case GHOSTTY_KEY_C: key = "c"
            case GHOSTTY_KEY_D: key = "d"
            case GHOSTTY_KEY_E: key = "e"
            case GHOSTTY_KEY_F: key = "f"
            case GHOSTTY_KEY_G: key = "g"
            case GHOSTTY_KEY_H: key = "h"
            case GHOSTTY_KEY_I: key = "i"
            case GHOSTTY_KEY_J: key = "j"
            case GHOSTTY_KEY_K: key = "k"
            case GHOSTTY_KEY_L: key = "l"
            case GHOSTTY_KEY_M: key = "m"
            case GHOSTTY_KEY_N: key = "n"
            case GHOSTTY_KEY_O: key = "o"
            case GHOSTTY_KEY_P: key = "p"
            case GHOSTTY_KEY_Q: key = "q"
            case GHOSTTY_KEY_R: key = "r"
            case GHOSTTY_KEY_S: key = "s"
            case GHOSTTY_KEY_T: key = "t"
            case GHOSTTY_KEY_U: key = "u"
            case GHOSTTY_KEY_V: key = "v"
            case GHOSTTY_KEY_W: key = "w"
            case GHOSTTY_KEY_X: key = "x"
            case GHOSTTY_KEY_Y: key = "y"
            case GHOSTTY_KEY_Z: key = "z"
            case GHOSTTY_KEY_DIGIT_0: key = "0"
            case GHOSTTY_KEY_DIGIT_1: key = "1"
            case GHOSTTY_KEY_DIGIT_2: key = "2"
            case GHOSTTY_KEY_DIGIT_3: key = "3"
            case GHOSTTY_KEY_DIGIT_4: key = "4"
            case GHOSTTY_KEY_DIGIT_5: key = "5"
            case GHOSTTY_KEY_DIGIT_6: key = "6"
            case GHOSTTY_KEY_DIGIT_7: key = "7"
            case GHOSTTY_KEY_DIGIT_8: key = "8"
            case GHOSTTY_KEY_DIGIT_9: key = "9"
            case GHOSTTY_KEY_BRACKET_LEFT: key = "["
            case GHOSTTY_KEY_BRACKET_RIGHT: key = "]"
            case GHOSTTY_KEY_MINUS: key = "-"
            case GHOSTTY_KEY_EQUAL: key = "="
            case GHOSTTY_KEY_COMMA: key = ","
            case GHOSTTY_KEY_PERIOD: key = "."
            case GHOSTTY_KEY_SLASH: key = "/"
            case GHOSTTY_KEY_SEMICOLON: key = ";"
            case GHOSTTY_KEY_QUOTE: key = "'"
            case GHOSTTY_KEY_BACKQUOTE: key = "`"
            case GHOSTTY_KEY_BACKSLASH: key = "\\"
            default:
                return nil
            }
        case GHOSTTY_TRIGGER_UNICODE:
            guard let scalar = UnicodeScalar(trigger.key.unicode) else { return nil }
            key = String(Character(scalar)).lowercased()
        case GHOSTTY_TRIGGER_CATCH_ALL:
            return nil
        default:
            return nil
        }

        let mods = trigger.mods.rawValue
        let command = (mods & GHOSTTY_MODS_SUPER.rawValue) != 0
        let shift = (mods & GHOSTTY_MODS_SHIFT.rawValue) != 0
        let option = (mods & GHOSTTY_MODS_ALT.rawValue) != 0
        let control = (mods & GHOSTTY_MODS_CTRL.rawValue) != 0

        // Ignore bogus empty triggers.
        if key.isEmpty || (!command && !shift && !option && !control) {
            return nil
        }

        return StoredShortcut(key: key, command: command, shift: shift, option: option, control: control)
    }

    private func handleQuitShortcut() -> Bool {
        NSApp.terminate(nil)
        return true
    }

    // MARK: - Quit confirmation

    @MainActor
    private final class PendingQuitConfirmation {
        let alert: NSAlert
        let host: NSWindow
        let reply = DeferredTerminationReply { NSApp.reply(toApplicationShouldTerminate: $0) }
        var closeObservers: [NSObjectProtocol] = []
        let alarm = QuitAlarmOverlay()
        /// C11H-267: the confirmed Quit's terminal stop answers this reply.
        var stopOwnsReply = false

        init(alert: NSAlert, host: NSWindow) {
            self.alert = alert
            self.host = host
        }
    }

    private var pendingQuitConfirmation: PendingQuitConfirmation?

    /// Cancel is the first button, so Return and Escape both keep c11 open.
    /// Quitting takes a click on Quit or a second Cmd+Q (the Quit button's
    /// key equivalent).
    private static let quitConfirmationQuitResponse = NSApplication.ModalResponse.alertSecondButtonReturn

    private static func currentQuitReason() -> OSType? {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventID == OSType(kAEQuitApplication),
              let reason = event.attributeDescriptor(forKeyword: OSType(kAEQuitReason)) else {
            return nil
        }
        // The reason arrives as typeType; typeCodeValue reads it, and
        // enumCodeValue covers a sender that coerces it to an enum.
        let code = reason.typeCodeValue
        return code != 0 ? code : reason.enumCodeValue
    }

    /// The window the quit sheet attaches to: the key main window if there is
    /// one, else any main window. Nil when no main window exists, in which
    /// case there is nothing on screen to lose.
    private func quitConfirmationHostWindow() -> NSWindow? {
        let candidates = ([NSApp.keyWindow, NSApp.mainWindow].compactMap { $0 }
            + mainWindowContexts.values.compactMap(\.window))
            .filter { isMainTerminalWindow($0) }
        return candidates.first(where: { $0.attachedSheet == nil }) ?? candidates.first
    }

    /// Explicit operator action, separate from Quit's persistent detach.
    /// A sheet keeps the socket and every terminal responsive while open.
    func confirmEndAllSessions() {
        guard let host = quitConfirmationHostWindow(), host.attachedSheet == nil else {
            NSSound.beep()
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "dialog.endAllSessions.title", defaultValue: "End all sessions?")
        // C11H-205: End All ends this c11's sessions; another c11 build's stay.
        alert.informativeText = String(localized: "dialog.endAllSessions.messageOwn", defaultValue: "This ends every terminal session this c11 started and all of their agents and jobs, including background jobs and nohup processes. Sessions another c11 build started keep running.")
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        let endButton = alert.addButton(withTitle: String(localized: "dialog.endAllSessions.end", defaultValue: "End All Sessions"))
        endButton.hasDestructiveAction = true
        alert.beginSheetModal(for: host) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            self?.endAllSessions()
        }
    }

    /// End All's selection, shared with a Quit that ends terminals (C11H-267).
    /// Stops automatic recovery on every terminal panel before any end can
    /// publish an ended lifecycle; a later ordinary close still works normally.
    private func prepareOwnedSessionsForEnd() -> (targets: [(Workspace, [TerminalPanel])], panelIdentities: [HCPanelIdentity]) {
        let targets = allMainWindowWorkspaces().map { workspace in
            (workspace, workspace.panels.values.compactMap { $0 as? TerminalPanel })
        }
        for (workspace, panels) in targets {
            workspace.prepareForEndAllSessions(panels.map(\.id))
        }
        let panelIdentities = targets.flatMap { _, panels in panels.compactMap { panel -> HCPanelIdentity? in
            guard let identity = panel.hcIdentity else { return nil }
            let creation = HCPanelRestoreState.shared.entry(for: panel.id)?.creation
            if creation?.outcome == .attempted || creation?.outcome == .unresolved {
                // A replacement keeps its old key while creation is pending.
                // Resolve the current intent so End All also ends its result.
                return HCPanelIdentity(panelID: identity.panelID, persistence: identity.persistence,
                    creationID: identity.creationID, origin: identity.origin)
            }
            return identity
        }}
        return (targets, panelIdentities)
    }

    /// Tombstones the panels' conversations (ended on purpose), reads the
    /// inventory, and returns this install's terminals to end: visible and
    /// hidden panels, and inventory-only ones, local and on linked machines.
    private func resolveOwnedSessionsForEnd(targets: [(Workspace, [TerminalPanel])], panelIdentities: [HCPanelIdentity],
                                            inventorySource: (any HCInventorySource)?) async
        -> (identities: [HCPanelIdentity], snapshot: HCInventorySnapshot) {
        await StartupConversationAudit.shared.awaitSeeded()
        for (_, panels) in targets {
            for panel in panels {
                await ConversationStore.shared.tombstone(surfaceId: panel.id.uuidString,
                    reason: "operator ended all sessions")
            }
        }
        var inventory = await inventorySource?.snapshot()
        if let current = inventory, case .pending = current.readiness {
            inventory = await inventorySource?.refresh()
        }
        let revision = HCRevision(connectionGeneration: 0, sequence: 0)
        let snapshot = inventory ?? HCInventorySnapshot(readiness: .pending(.backendNotInstalled), revision: revision)
        let identities = HCEndAllTargets.identities(panels: panelIdentities, inventory: snapshot,
                                                    appInstallID: HCOwnerLabels.appInstallID)
        return (identities, snapshot)
    }

    private func endAllSessions() {
        let (targets, panelIdentities) = prepareOwnedSessionsForEnd()
        let inventorySource = HCBackendComposition.shared.inventory
        let coordinator = HCSessionEnd.coordinator
        Task { @MainActor [weak self] in
            guard let self else { return }
            let (identities, snapshot) = await self.resolveOwnedSessionsForEnd(
                targets: targets, panelIdentities: panelIdentities, inventorySource: inventorySource)
            coordinator?.requestEnd(identities, origin: .endAll)
            let outcomes = await coordinator?.outcomes(for: identities.map(\.panelID), timeout: 2) ?? [:]
            let hasPersistentBackend = inventorySource != nil || !identities.isEmpty
            let inventoryReady: Bool
            if case .ready = snapshot.readiness { inventoryReady = true } else { inventoryReady = false }
            let unconfirmed = !identities.isEmpty && (coordinator == nil || identities.contains {
                outcomes[$0.panelID]?.isSettled != true
            })
            // C11H-415/C11H-417: ends a c11 app holds are named in the sheet; their
            // lasting notice comes from the end coordinator.
            let held = HCCloseOutcomeReport.report(outcomes, live: []).heldByApp
            // Exec fallback has no persistent lifecycle notice. Use the
            // existing last-panel close path, which removes an empty workspace
            // instead of automatically creating another terminal.
            for (workspace, panels) in targets {
                for panel in panels where panel.hcIdentity?.persistence != .persistent {
                    self.workspaceManagerFor(workspaceId: workspace.id)?
                        .closePanelAfterChildExited(workspaceId: workspace.id, surfaceId: panel.id)
                }
            }
            if unconfirmed || (hasPersistentBackend && !inventoryReady), let host = self.quitConfirmationHostWindow() {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = String(localized: "dialog.endAllSessions.pendingTitle", defaultValue: "Some sessions may still be running")
                alert.informativeText = coordinator == nil
                    ? String(localized: "dialog.endAllSessions.unavailableMessage", defaultValue: "The session backend is unavailable. Reconnect and choose End All Sessions again to confirm that every session has ended.")
                    : String(localized: "dialog.endAllSessions.pendingMessage", defaultValue: "End requests for known sessions are saved and will continue when the backend is available. If the session inventory could not be read, reconnect and choose End All Sessions again to include every session.")
                        + (held > 0 ? "\n\n" + HCCloseOutcomeReport.heldNotice(count: held).body : "")
                alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))
                // Completion-handler form: the async overload would suspend
                // this task until the operator answers the sheet.
                alert.beginSheetModal(for: host, completionHandler: nil)
            }
        }
    }

    private func presentQuitConfirmation(on host: NSWindow) -> NSApplication.TerminateReply {
        // Quit must never read as Close Workspace: a red power icon, what is
        // open, a red Quit button, and every c11 window behind the sheet
        // turned red with a scrolling ribbon (QuitAlarmOverlay).
        let alert = NSAlert()
        // .warning shows the custom icon alone; .critical shrinks it to a
        // badge on a caution triangle.
        alert.alertStyle = .warning
        alert.icon = QuitAlarmOverlay.powerIcon()
        alert.messageText = String(localized: "dialog.quitC11h.titleAll", defaultValue: "Quit all of c11?")
        // C11H-267: with Keep Terminals After Quit off, this quit ends them.
        alert.informativeText = QuitTerminalsSettings.keepsTerminals()
            ? String(localized: "dialog.quitC11h.message", defaultValue: "Persistent terminals and agents keep running. You can return to them when you reopen c11. Nonpersistent sessions end when you quit.")
            : String(localized: "dialog.quitC11h.messageEnds", defaultValue: "Keep Terminals After Quit is off, so quitting ends every terminal on this Mac and the jobs inside them.")
        let openWorkspaces = allMainWindowWorkspaces()
        alert.accessoryView = QuitAlarmOverlay.countsPanel(
            windows: mainWindowContexts.count,
            workspaces: openWorkspaces.count,
            panels: openWorkspaces.reduce(0) { $0 + $1.panels.count }
        )
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        let quitButton = alert.addButton(withTitle: String(localized: "dialog.quitC11h.quitAll", defaultValue: "Quit c11  ⌘Q"))
        quitButton.keyEquivalent = "q"
        quitButton.keyEquivalentModifierMask = [.command]
        quitButton.hasDestructiveAction = true
        quitButton.bezelColor = .systemRed

        bringToFront(host)
        // Every main window already shows a sheet. A second sheet would queue
        // unseen behind it, and an app-modal alert would block main for a
        // quit an agent can send, so refuse; the operator answers the open
        // sheet and quits again.
        if host.attachedSheet != nil {
            NSSound.beep()
            return .terminateCancel
        }
        let pending = PendingQuitConfirmation(alert: alert, host: host)
        pendingQuitConfirmation = pending
        pending.alarm.show(on: mainWindowContexts.values.compactMap(\.window).filter { isMainTerminalWindow($0) })
        for window in [host, alert.window] {
            pending.closeObservers.append(NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self, weak pending, reply = pending.reply] _ in
                // Let the normal sheet completion win when it has an answer.
                // Otherwise a disappearing host must not strand AppKit.
                DispatchQueue.main.async {
                    guard let self, let pending else {
                        reply.resolve(false)
                        return
                    }
                    self.finishQuitConfirmation(pending, shouldQuit: false)
                }
            })
        }
        alert.beginSheetModal(for: host) { [weak self, weak pending, reply = pending.reply] response in
            guard let self, let pending else {
                reply.resolve(false)
                return
            }
            self.finishQuitConfirmation(pending, shouldQuit: response == Self.quitConfirmationQuitResponse)
        }
        return .terminateLater
    }

    private func finishQuitConfirmation(_ pending: PendingQuitConfirmation, shouldQuit: Bool) {
        // A dismissal below can reenter here (sheet completion, window close),
        // and an update relaunch can arrive; once the stop owns the reply,
        // only the stop answers it.
        guard !pending.stopOwnsReply else { return }
        let dismiss = { [self] in
            if pendingQuitConfirmation === pending {
                pendingQuitConfirmation = nil
            }
            pending.closeObservers.forEach(NotificationCenter.default.removeObserver)
            pending.closeObservers.removeAll()
            pending.alarm.hide()
            if shouldQuit { isTerminatingApp = true }
            if pending.host.attachedSheet === pending.alert.window {
                pending.host.endSheet(pending.alert.window, returnCode: shouldQuit
                    ? Self.quitConfirmationQuitResponse : .alertFirstButtonReturn)
            }
        }
        // C11H-267: Keep Terminals After Quit off. The terminals end, then the
        // reply; the reply is claimed before the sheet is dismissed.
        if shouldQuit, quitEndsTerminals, quitTerminalStop.state == .idle {
            pending.stopOwnsReply = true
            let reply = pending.reply
            beginQuitTerminalStop { reply.resolve(true) }
            dismiss()
            return
        }
        pending.reply.resolve(shouldQuit, beforeReply: dismiss)
    }

    func promptRenameSelectedWorkspace() -> Bool {
        guard let workspaceManager,
              let workspaceId = workspaceManager.selectedWorkspaceId,
              let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) else {
            NSSound.beep()
            return false
        }

        let alert = NSAlert()
        alert.messageText = String(localized: "dialog.renameWorkspace.title", defaultValue: "Rename Workspace")
        alert.informativeText = String(localized: "dialog.renameWorkspace.message", defaultValue: "Any text works. Workspace names show in the sidebar.")
        let input = NSTextField(string: workspace.customTitle ?? workspace.title)
        input.placeholderString = String(localized: "dialog.renameWorkspace.placeholder", defaultValue: "Workspace name")
        input.frame = NSRect(x: 0, y: 0, width: 240, height: 22)
        alert.accessoryView = input
        alert.addButton(withTitle: String(localized: "common.rename", defaultValue: "Rename"))
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        let alertWindow = alert.window
        alertWindow.initialFirstResponder = input
        DispatchQueue.main.async {
            alertWindow.makeFirstResponder(input)
            input.selectText(nil)
        }

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return true }
        workspaceManager.setCustomTitle(workspaceId: workspace.id, title: input.stringValue)
        return true
    }

    private func withOperatorShortcutIntent<T>(_ operatorIntent: Bool, _ body: () -> T) -> T {
        operatorIntent ? SocketCommandContext.withContext(nil, body) : body()
    }

    private func handleCustomShortcut(event: NSEvent, operatorIntent: Bool = false) -> Bool {
        // C11H-260: panels a real keystroke creates are the operator's.
        let originScope = operatorIntent ? PanelLineage.shared.enterOrigin(.operator) : nil
        defer { if let originScope { PanelLineage.shared.exitOrigin(originScope) } }
        // The New Workspace picker is a window, not a sheet, so the modal
        // guards below never see it. Its chords (⌘1–⌘9 open a pin, ⌘F focuses
        // search, ⌘W closes it) are the picker's own; ⌘W would otherwise close
        // a pane of the window behind it.
        if let picker = createWorkspaceSheetWindow, event.window === picker,
           PickerShortcutPolicy.appShouldStandAside(
               flags: event.modifierFlags,
               chars: event.charactersIgnoringModifiers ?? ""
           ) {
            return false
        }
        // `charactersIgnoringModifiers` can be nil for some synthetic NSEvents and certain special keys.
        // Treat nil as "" and rely on keyCode/layout-aware fallback logic where needed.
        let chars = (event.charactersIgnoringModifiers ?? "").lowercased()
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let hasControl = flags.contains(.control)
        let hasCommand = flags.contains(.command)
        let hasOption = flags.contains(.option)
        let isControlOnly = hasControl && !hasCommand && !hasOption
        let controlDChar = chars == "d" || event.characters == "\u{04}"
        let isControlD = isControlOnly && (controlDChar || event.keyCode == 2)
#if DEBUG
        if isControlD {
            writeChildExitKeyboardProbe(
                [
                    "probeAppShortcutCharsHex": childExitKeyboardProbeHex(event.characters),
                    "probeAppShortcutCharsIgnoringHex": childExitKeyboardProbeHex(event.charactersIgnoringModifiers),
                    "probeAppShortcutKeyCode": String(event.keyCode),
                    "probeAppShortcutModsRaw": String(event.modifierFlags.rawValue),
                ],
                increments: ["probeAppShortcutCtrlDSeenCount": 1]
            )
        }
#endif

        // Don't steal shortcuts from close-confirmation alerts. Keep standard alert key
        // equivalents working and avoid surprising actions while the confirmation is up.
        let closeConfirmationTitles = [
            String(localized: "dialog.closeWorkspace.title", defaultValue: "Close workspace?"),
            String(localized: "dialog.closeWorkspaces.title", defaultValue: "Close workspaces?"),
            String(localized: "dialog.closeTab.title", defaultValue: "Close panel?"),
            String(localized: "dialog.closeOtherTabs.title", defaultValue: "Close other panels?"),
            String(localized: "dialog.closeWindow.title", defaultValue: "Close window?"),
        ]
        let closeConfirmationPanel = NSApp.windows
            .compactMap { $0 as? NSPanel }
            .first { panel in
                guard panel.isVisible, let root = panel.contentView else { return false }
                return closeConfirmationTitles.contains { title in
                    findStaticText(in: root, equals: title)
                }
            }
        // Pane-anchored interaction overlays are NOT NSPanels — they live inside the
        // key window's portal/SwiftUI hierarchy. Gate the same shortcuts here so the
        // overlay sees the Cmd+D accept and other app shortcuts stay suppressed while
        // a dialog is visible (plan §4.8).
        //
        // C11-30: workspace-scoped close-confirmation overlay follows the same
        // contract — Cmd+D accepts, app-level shortcuts stay suppressed.
        let shortcutWorkspaceManager = workspaceManagerForShortcutEvent(event)
        let paneInteractionActive = shortcutWorkspaceManager?.hasActivePaneInteraction ?? false
        let workspaceCloseOverlayActive = shortcutWorkspaceManager?.hasActiveWorkspaceCloseInteraction ?? false

        // Destructive confirmations take a click on the destructive button.
        // Cmd+D is also Split Right, so it never accepts a close: habit must
        // not be able to confirm one.
        if closeConfirmationPanel != nil {
            return false
        }

        if workspaceCloseOverlayActive {
            // C11-30: workspace-scoped close-confirmation overlay. All app-level
            // shortcuts stay suppressed so keybindings (Cmd+D included) don't
            // fire through the overlay.
            // Esc fallback for cases where the overlay host did not receive
            // keyDown directly (WKWebView responder edge cases). keyCode 53 = Esc.
            let hasAppShortcutModifier = hasCommand || hasControl || hasOption
            if !hasAppShortcutModifier,
               event.keyCode == 53,
               shortcutWorkspaceManager?.cancelActiveWorkspaceCloseInteractionInKeyWorkspace() == true {
                return true
            }
            // The overlay host asks for first responder and Ghostty refuses.
            // Deliver Return only after the card has reported itself on screen,
            // and only when the key was typed into a main terminal window.
            // The monitor sees every window; a Return in the New Workspace
            // picker must not confirm the card.
            if !hasAppShortcutModifier,
               let eventWindow = event.window ?? NSApp.window(withWindowNumber: event.windowNumber),
               isMainTerminalWindow(eventWindow),
               shortcutWorkspaceManager?.handleVisibleWorkspaceCloseKeyInKeyWorkspace(event) == true {
                return true
            }
            return hasAppShortcutModifier
        }

        if paneInteractionActive {
            // Route Cmd+D through to the pane-interaction runtime: it accepts the
            // topmost card in the focused workspace, but never a destructive
            // confirm. All app-level *shortcuts* are swallowed while
            // the dialog is visible so keybindings don't fire through the overlay.
            //
            // The caller is an NSEvent local monitor (see installAppMonitor:
            // true → return nil = consume, false → return event = pass through).
            // We normally return `true` only for actual app-level shortcuts —
            // i.e. Command/Control/Option modified events. A narrow set of plain
            // dialog-control keys is also routed here as a fallback for the
            // AppKitWindow / WKWebView responder cases where the overlay host did
            // not receive keyDown directly.
            if matchShortcut(
                event: event,
                shortcut: StoredShortcut(key: "d", command: true, shift: false, option: false, control: false)
            ), shortcutWorkspaceManager?.acceptActivePaneInteractionInKeyWorkspace(includingDestructiveConfirms: false) == true {
                return true
            }
            let hasAppShortcutModifier = hasCommand || hasControl || hasOption
            if !hasAppShortcutModifier,
               shortcutWorkspaceManager?.handleActivePaneInteractionKeyEventInKeyWorkspace(event) == true {
                return true
            }
            return hasAppShortcutModifier
        }

        if NSApp.modalWindow != nil || NSApp.keyWindow?.attachedSheet != nil {
            return false
        }

        let normalizedFlags = flags.subtracting([.numericPad, .function, .capsLock])
        let commandPaletteTargetWindow = commandPaletteWindowForShortcutEvent(event)
        let commandPaletteShortcutWindow = shouldHandleCommandPaletteShortcutEvent(
            event,
            paletteWindow: commandPaletteTargetWindow
        ) ? commandPaletteTargetWindow : nil
        let commandPaletteVisibleInTargetWindow = commandPaletteShortcutWindow.map {
            isCommandPaletteVisible(for: $0)
        } ?? false
        let commandPalettePendingOpenInTargetWindow = commandPaletteTargetWindow.map {
            isCommandPalettePendingOpen(for: $0)
        } ?? false
        let commandPaletteOverlayVisibleInTargetWindow = commandPaletteTargetWindow.map {
            isCommandPaletteOverlayPresented(in: $0)
        } ?? false
        let commandPaletteResponderActiveInTargetWindow = commandPaletteTargetWindow.map {
            isCommandPaletteResponderActive(in: $0)
        } ?? false
        let commandPaletteInteractiveInTargetWindow =
            commandPaletteVisibleInTargetWindow
            || commandPaletteOverlayVisibleInTargetWindow
            || commandPaletteResponderActiveInTargetWindow
        let commandPaletteEffectiveInTargetWindow =
            commandPaletteInteractiveInTargetWindow
            || commandPalettePendingOpenInTargetWindow

        if normalizedFlags.isEmpty, event.keyCode == 53 {
            let activePaletteWindow = activeCommandPaletteWindow()
            let escapePaletteWindow: NSWindow? = {
                if let targetWindow = commandPaletteTargetWindow {
                    guard commandPaletteEffectiveInTargetWindow else {
                        return nil
                    }
                    return targetWindow
                }
                return activePaletteWindow
            }()
#if DEBUG
            dlog(
                "shortcut.escape route target={\(debugWindowToken(commandPaletteTargetWindow))} " +
                "active={\(debugWindowToken(activePaletteWindow))} " +
                "visibleTarget=\(commandPaletteVisibleInTargetWindow ? 1 : 0) " +
                "pendingTarget=\(commandPalettePendingOpenInTargetWindow ? 1 : 0) " +
                "overlayTarget=\(commandPaletteOverlayVisibleInTargetWindow ? 1 : 0) " +
                "responderTarget=\(commandPaletteResponderActiveInTargetWindow ? 1 : 0) " +
                "effectiveTarget=\(commandPaletteEffectiveInTargetWindow ? 1 : 0) " +
                "\(debugShortcutRouteSnapshot(event: event))"
            )
            if commandPaletteTargetWindow != nil,
               !commandPaletteVisibleInTargetWindow,
               !commandPalettePendingOpenInTargetWindow,
               (commandPaletteOverlayVisibleInTargetWindow || commandPaletteResponderActiveInTargetWindow) {
                dlog(
                    "shortcut.escape stateMismatch target={\(debugWindowToken(commandPaletteTargetWindow))} " +
                    "overlayTarget=\(commandPaletteOverlayVisibleInTargetWindow ? 1 : 0) " +
                    "responderTarget=\(commandPaletteResponderActiveInTargetWindow ? 1 : 0)"
                )
            }
#endif
            if let paletteWindow = escapePaletteWindow,
               isCommandPaletteEffectivelyVisible(in: paletteWindow) {
                if commandPaletteMarkedTextInput(in: paletteWindow) != nil {
#if DEBUG
                    dlog(
                        "shortcut.escape imeMarkedTextBypass consumed=0 target={\(debugWindowToken(paletteWindow))}"
                    )
#endif
                    return false
                }
                clearCommandPalettePendingOpen(for: paletteWindow)
                beginCommandPaletteEscapeSuppression(for: paletteWindow)
                NotificationCenter.default.post(name: .commandPaletteToggleRequested, object: paletteWindow)
#if DEBUG
                dlog("shortcut.escape paletteDismiss consumed=1 target={\(debugWindowToken(paletteWindow))}")
#endif
                return true
            }
            let suppressionWindow = commandPaletteTargetWindow
                ?? event.window
                ?? NSApp.keyWindow
                ?? NSApp.mainWindow
            if shouldConsumeSuppressedEscape(event: event, window: suppressionWindow) {
#if DEBUG
                dlog(
                    "shortcut.escape suppressionConsume consumed=1 target={\(debugWindowToken(suppressionWindow))} " +
                    "repeat=\(event.isARepeat ? 1 : 0)"
                )
#endif
                return true
            }
            if let requestAge = recentCommandPaletteRequestAge(for: suppressionWindow) {
                beginCommandPaletteEscapeSuppression(for: suppressionWindow)
#if DEBUG
                dlog(
                    "shortcut.escape requestGraceConsume consumed=1 target={\(debugWindowToken(suppressionWindow))} " +
                    "ageMs=\(Int(requestAge * 1000)) repeat=\(event.isARepeat ? 1 : 0)"
                )
#endif
                return true
            }
#if DEBUG
            dlog(
                "shortcut.escape paletteDismiss consumed=0 target={\(debugWindowToken(commandPaletteTargetWindow))} " +
                "active={\(debugWindowToken(activePaletteWindow))}"
            )
#endif
        }

        if let delta = commandPaletteSelectionDeltaForKeyboardNavigation(
            flags: event.modifierFlags,
            chars: chars,
            keyCode: event.keyCode
        ),
           commandPaletteInteractiveInTargetWindow,
           let paletteWindow = commandPaletteShortcutWindow {
            NotificationCenter.default.post(
                name: .commandPaletteMoveSelection,
                object: paletteWindow,
                userInfo: ["delta": delta]
            )
            return true
        }

        if commandPaletteInteractiveInTargetWindow,
           let paletteWindow = commandPaletteShortcutWindow {
            let paletteFieldEditorHasMarkedText = commandPaletteFieldEditorHasMarkedText(in: paletteWindow)
            if normalizedFlags.isEmpty, event.keyCode == 53 {
                if paletteFieldEditorHasMarkedText {
                    return false
                }
                NotificationCenter.default.post(name: .commandPaletteDismissRequested, object: paletteWindow)
                return true
            }

            if shouldSubmitCommandPaletteWithReturn(
                keyCode: event.keyCode,
                flags: event.modifierFlags
            ) {
                if paletteFieldEditorHasMarkedText {
                    return false
                }
                NotificationCenter.default.post(name: .commandPaletteSubmitRequested, object: paletteWindow)
                return true
            }
        }

        // Guard against stale browserAddressBarFocusedPanelId after focus transitions
        // (e.g., split that doesn't properly blur the address bar). If the first responder
        // is a terminal surface, the address bar can't be focused.
        if browserAddressBarFocusedPanelId != nil,
           cmuxOwningGhosttyView(for: NSApp.keyWindow?.firstResponder) != nil {
#if DEBUG
            let stalePanelToken = browserAddressBarFocusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
            let firstResponderType = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            dlog(
                "browser.focus.addressBar.staleClear panel=\(stalePanelToken) " +
                "reason=terminal_first_responder fr=\(firstResponderType)"
            )
#endif
            browserAddressBarFocusedPanelId = nil
            stopBrowserOmnibarSelectionRepeat()
        }

        // Keep Cmd+P/Cmd+N inside the focused browser omnibar for Chrome-like
        // suggestion navigation, and avoid opening command palette switcher.
        // Scope the omnibar check to the shortcut's routed window context so a
        // focused omnibar in another window does not suppress Cmd+P here.
        let hasFocusedAddressBarInShortcutContext = focusedBrowserAddressBarPanelIdForShortcutEvent(event) != nil
        let isCommandShiftP = matchShortcut(
            event: event,
            shortcut: StoredShortcut(key: "p", command: true, shift: true, option: false, control: false)
        )
        if isCommandShiftP {
            let targetWindow = commandPaletteTargetWindow ?? event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
            requestCommandPaletteCommands(preferredWindow: targetWindow, source: "shortcut.cmdShiftP")
            return true
        }

        let isCommandP = !hasFocusedAddressBarInShortcutContext
            && matchShortcut(
                event: event,
                shortcut: StoredShortcut(key: "p", command: true, shift: false, option: false, control: false)
            )
        if isCommandP {
            let targetWindow = commandPaletteTargetWindow ?? event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
            requestCommandPaletteSwitcher(preferredWindow: targetWindow, source: "shortcut.cmdP")
            return true
        }

        if shouldConsumeShortcutWhileCommandPaletteVisible(
            isCommandPaletteVisible: commandPaletteEffectiveInTargetWindow,
            normalizedFlags: normalizedFlags,
            chars: chars,
            keyCode: event.keyCode
        ) {
            return true
        }

        if matchShortcut(
            event: event,
            shortcut: StoredShortcut(key: "q", command: true, shift: false, option: false, control: false)
        ) {
            return handleQuitShortcut()
        }
        if matchShortcut(
            event: event,
            shortcut: StoredShortcut(key: ",", command: true, shift: true, option: false, control: false)
        ) {
            GhosttyApp.shared.reloadConfiguration(source: "shortcut.cmd_shift_comma")
            return true
        }

        if shouldToggleMainWindowFullScreenForCommandControlFShortcut(
            flags: event.modifierFlags,
            chars: chars,
            keyCode: event.keyCode
        ) {
            guard let targetWindow = mainWindowForShortcutEvent(event) else {
                return false
            }
            targetWindow.toggleFullScreen(nil)
            return true
        }

        // When the terminal has active IME composition (e.g. Korean, Japanese, Chinese
        // input), don't intercept non-Cmd key events — let them flow through to the
        // input method. Cmd-based shortcuts (Cmd+T, Cmd+Shift+L, etc.) should still
        // work during composition since Cmd is never part of IME input sequences.
        if !normalizedFlags.contains(.command),
           let ghosttyView = cmuxOwningGhosttyView(for: NSApp.keyWindow?.firstResponder),
           ghosttyView.hasMarkedText() {
            return false
        }

        // Share the visible Feed's scoped router with its local monitor. Another
        // window's Escape/Return/typing must not be swallowed by an open popover.
        if titlebarAccessoryController.handleFeedQuickViewKey(event) { return true }

        let hasEventWindowContext = shortcutEventHasAddressableWindow(event)
        let didSynchronizeShortcutContext = synchronizeShortcutRoutingContext(event: event)
        if hasEventWindowContext && !didSynchronizeShortcutContext {
#if DEBUG
            dlog("handleCustomShortcut: unresolved event window context; bypassing app shortcut handling")
#endif
            return false
        }

        // Keep keyboard routing deterministic after split close/reparent transitions:
        // before processing shortcuts, converge first responder with the focused terminal panel.
        if isControlD {
#if DEBUG
            let selected = workspaceManager?.selectedWorkspaceId?.uuidString.prefix(5) ?? "nil"
            let focused = workspaceManager?.selectedWorkspace?.focusedPanelId?.uuidString.prefix(5) ?? "nil"
            let frType = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            dlog("shortcut.ctrlD stage=preReconcile selected=\(selected) focused=\(focused) fr=\(frType)")
#endif
            workspaceManager?.reconcileFocusedPanelFromFirstResponderForKeyboard()
            #if DEBUG
            let frAfterType = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            dlog("shortcut.ctrlD stage=postReconcile fr=\(frAfterType)")
            writeChildExitKeyboardProbe([:], increments: ["probeAppShortcutCtrlDPassedCount": 1])
            #endif
            // Ctrl+D belongs to the focused terminal surface; never treat it as an app shortcut.
            return false
        }

        // Markdown outline uses the customizable shortcut registry. Find stays
        // on the existing Find menu route through WorkspaceManager.startSearch.
        if MarkdownReaderShortcutRouter.routeOutlineToggle(
            event: event,
            panel: workspaceManager?.focusedMarkdownPanel,
            matches: { self.matchShortcut(event: $0, shortcut: $1) }
        ) { return true }


        // Chrome-like omnibar navigation while holding Cmd+N / Ctrl+N / Cmd+P / Ctrl+P.
        if let delta = browserOmnibarSelectionDeltaForCommandNavigation(
            hasFocusedAddressBar: hasFocusedAddressBarInShortcutContext,
            flags: flags,
            chars: chars
        ) {
            dispatchBrowserOmnibarSelectionMove(delta: delta)
            startBrowserOmnibarSelectionRepeatIfNeeded(keyCode: event.keyCode, delta: delta)
            return true
        }

        if let delta = browserOmnibarSelectionDeltaForArrowNavigation(
            hasFocusedAddressBar: hasFocusedAddressBarInShortcutContext,
            flags: event.modifierFlags,
            keyCode: event.keyCode
        ) {
            dispatchBrowserOmnibarSelectionMove(delta: delta)
            return true
        }

        // Fast path for normal typing and terminal navigation keys (for example Up-arrow
        // history): after command-palette/notification handling and browser omnibar
        // arrow navigation above, plain key events have no app-level shortcut behavior.
        if normalizedFlags.isEmpty {
            return false
        }

        // Let omnibar-local Emacs navigation (Cmd/Ctrl+N/P) win while the browser
        // address bar is focused. Without this, app-level Cmd+N can steal focus.
        if shouldBypassAppShortcutForFocusedBrowserAddressBar(
            hasFocusedAddressBar: hasFocusedAddressBarInShortcutContext,
            flags: flags,
            chars: chars
        ) {
            return false
        }

        // Primary UI shortcuts
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .toggleSidebar)) {
            _ = toggleSidebarInActiveMainWindow()
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .newWorkspace)) {
#if DEBUG
            dlog("shortcut.action name=newWorkspace \(debugShortcutRouteSnapshot(event: event))")
#endif
            // Cmd+N: present the New Workspace dialog. The presenter falls
            // back to `openNewMainWindow` when there are no main windows
            // yet, so all callers (menu, shortcut, "+") share one entry
            // point.
            presentCreateWorkspaceSheet()
            return true
        }

        // New Window: Cmd+Shift+N
        // Handled here instead of relying on SwiftUI's CommandGroup menu item because
        // after a browser panel has been shown, SwiftUI's menu dispatch can silently
        // consume the key equivalent without firing the action closure.
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .newWindow)) {
            openNewMainWindow(nil)
            return true
        }

        // Check Show Notifications shortcut
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .showNotifications)) {
            toggleNotificationsPopover(animated: false, anchorView: fullscreenControlsViewModel?.notificationsAnchorView)
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .sendFeedback)) {
            guard let targetContext = preferredMainWindowContextForShortcuts(event: event),
                  let targetWindow = targetContext.window ?? windowForMainWindowId(targetContext.windowId) else {
                return false
            }
            setActiveMainWindow(targetWindow)
            bringToFront(targetWindow)
            NotificationCenter.default.post(name: .feedbackComposerRequested, object: targetWindow)
            return true
        }

        // Check Jump to Unread shortcut
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .jumpToUnread)) {
#if DEBUG
            if ProcessInfo.processInfo.environment["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
                writeJumpUnreadTestData(["jumpUnreadShortcutHandled": "1"])
            }
#endif
            if operatorIntent { operatorJumpToLatestUnread() }
            else { jumpToLatestUnread() }
            return true
        }

        // Flash the currently focused panel so the user can visually confirm focus.
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .triggerFlash)) {
            workspaceManager?.triggerFocusFlash()
            return true
        }

        // Surface navigation: Cmd+Shift+] / Cmd+Shift+[
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .nextSurface)) {
            workspaceManager?.selectNextSurface()
            return true
        }
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .prevSurface)) {
            workspaceManager?.selectPreviousSurface()
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .toggleTerminalCopyMode)) {
            let handled = workspaceManager?.toggleFocusedTerminalCopyMode() ?? false
#if DEBUG
            dlog(
                "shortcut.action name=toggleTerminalCopyMode handled=\(handled ? 1 : 0) " +
                "\(debugShortcutRouteSnapshot(event: event))"
            )
#endif
            // Only consume when a focused terminal actually handled the toggle.
            // Otherwise allow the event to continue through the responder chain.
            return handled
        }

        // Workspace navigation: Cmd+Ctrl+] / Cmd+Ctrl+[
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .nextSidebarWorkspace)) {
#if DEBUG
            let selected = workspaceManager?.selectedWorkspaceId.map { String($0.uuidString.prefix(5)) } ?? "nil"
            dlog(
                "ws.shortcut dir=next repeat=\(event.isARepeat ? 1 : 0) keyCode=\(event.keyCode) selected=\(selected)"
            )
#endif
            withOperatorShortcutIntent(operatorIntent) {
                workspaceManager?.selectNextWorkspace(cause: "shortcut")
                workspaceManager?.acknowledgeOperatorOpen(workspaceId: workspaceManager?.selectedWorkspaceId)
            }
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .prevSidebarWorkspace)) {
#if DEBUG
            let selected = workspaceManager?.selectedWorkspaceId.map { String($0.uuidString.prefix(5)) } ?? "nil"
            dlog(
                "ws.shortcut dir=prev repeat=\(event.isARepeat ? 1 : 0) keyCode=\(event.keyCode) selected=\(selected)"
            )
#endif
            withOperatorShortcutIntent(operatorIntent) {
                workspaceManager?.selectPreviousWorkspace(cause: "shortcut")
                workspaceManager?.acknowledgeOperatorOpen(workspaceId: workspaceManager?.selectedWorkspaceId)
            }
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .renameWorkspace)) {
            return requestRenameWorkspaceViaCommandPalette(
                preferredWindow: commandPaletteTargetWindow ?? event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
            )
        }

        if matchShortcut(
            event: event,
            shortcut: StoredShortcut(key: "t", command: true, shift: false, option: true, control: false)
        ) {
            if let targetWindow = event.window ?? NSApp.keyWindow ?? NSApp.mainWindow,
               targetWindow.identifier?.rawValue == "cmux.settings" {
                targetWindow.performClose(nil)
            } else {
                let targetWindow = event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
                if let terminalContext = focusedTerminalShortcutContext(preferredWindow: targetWindow) {
                    terminalContext.workspaceManager.closeOtherPanelsInFocusedPaneWithConfirmation()
                } else {
                    workspaceManager?.closeOtherPanelsInFocusedPaneWithConfirmation()
                }
            }
            return true
        }

        // [TextBox] Cmd+Option+B — toggle TextBox Input (plan §4.6).
        // The default chord was chosen to avoid the Cmd+Option+T
        // collision with close-other-tabs above. Behavior is gated by
        // `TextBoxInputSettings.shortcutBehavior` (toggleDisplay vs.
        // toggleFocus), resolved inside `Workspace.toggleTextBoxMode`.
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .toggleTextBoxInput)) {
            let targetWindow = event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
            if let terminalContext = focusedTerminalShortcutContext(preferredWindow: targetWindow),
               let workspace = terminalContext.workspaceManager.workspaces.first(where: { $0.id == terminalContext.workspaceId }) {
                workspace.toggleTextBoxMode(.default)
            }
            return true
        }

        // Cmd+W must close the focused panel even if first-responder momentarily lags on a
        // browser NSTextView during split focus transitions.
        if matchShortcut(
            event: event,
            shortcut: StoredShortcut(key: "w", command: true, shift: false, option: false, control: false)
        ) {
            // Browser popup windows primarily intercept Cmd+W in BrowserPopupPanel.
            // This AppDelegate path is a fallback for cases where AppKit routes the
            // event through the global shortcut handler first.
            if let targetWindow = [NSApp.keyWindow, event.window]
                .compactMap({ $0 })
                .first(where: { $0.identifier?.rawValue == "cmux.browser-popup" }) {
#if DEBUG
                dlog("shortcut.cmdW route=browserPopup")
#endif
                targetWindow.performClose(nil)
                return true
            } else if let targetWindow = event.window ?? NSApp.keyWindow ?? NSApp.mainWindow,
               cmuxWindowShouldOwnCloseShortcut(targetWindow) {
                targetWindow.performClose(nil)
            } else {
                let targetWindow = event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
                if let terminalContext = focusedTerminalShortcutContext(preferredWindow: targetWindow) {
#if DEBUG
                    dlog(
                        "shortcut.cmdW route=ghostty workspace=\(terminalContext.workspaceId.uuidString.prefix(5)) " +
                        "panel=\(terminalContext.panelId.uuidString.prefix(5)) selected=\(terminalContext.workspaceManager.selectedWorkspaceId?.uuidString.prefix(5) ?? "nil")"
                    )
#endif
                    terminalContext.workspaceManager.closePanelWithConfirmation(
                        workspaceId: terminalContext.workspaceId,
                        surfaceId: terminalContext.panelId
                    )
                } else {
#if DEBUG
                    dlog("shortcut.cmdW route=focusedPanelFallback")
#endif
                    workspaceManager?.closeCurrentPanelWithConfirmation()
                }
            }
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .closeWorkspace)) {
            workspaceManager?.closeCurrentWorkspaceWithConfirmation()
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .closeWindow)) {
            guard let targetWindow = event.window ?? NSApp.keyWindow ?? NSApp.mainWindow else {
                NSSound.beep()
                return true
            }
            closeWindowWithConfirmation(targetWindow)
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .renamePanel)) {
            // Keep Cmd+R browser reload behavior when a browser panel is focused.
            if workspaceManager?.focusedBrowserPanel != nil {
                return false
            }
            let targetWindow = commandPaletteTargetWindow ?? event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
            requestCommandPaletteRenamePanel(preferredWindow: targetWindow, source: "shortcut.renameTab")
            return true
        }

        // Numeric shortcuts for specific sidebar tabs: Cmd+1-9 (9 = last workspace)
        if flags == [.command],
           let manager = workspaceManager,
           let num = Int(chars),
           let targetIndex = WorkspaceShortcutMapper.workspaceIndex(forCommandDigit: num, workspaceCount: manager.workspaces.count) {
#if DEBUG
            dlog(
                "shortcut.action name=workspaceDigit digit=\(num) targetIndex=\(targetIndex) manager=\(debugManagerToken(manager)) \(debugShortcutRouteSnapshot(event: event))"
            )
#endif
            withOperatorShortcutIntent(operatorIntent) {
                manager.selectWorkspace(at: targetIndex, cause: "shortcut")
                manager.acknowledgeOperatorOpen(workspaceId: manager.selectedWorkspaceId)
            }
            return true
        }

        // Numeric shortcuts for surfaces within pane: Ctrl+1-9 (9 = last)
        if flags == [.control] {
            if let num = Int(chars), num >= 1 && num <= 9 {
                if num == 9 {
                    workspaceManager?.selectLastSurface()
                } else {
                    workspaceManager?.selectSurface(at: num - 1)
                }
                return true
            }
        }

        // Pane focus navigation (defaults to Cmd+Option+Arrow, but can be customized to letter/number keys).
        if matchDirectionalShortcut(
            event: event,
            shortcut: KeyboardShortcutSettings.shortcut(for: .focusLeft),
            arrowGlyph: "←",
            arrowKeyCode: 123
        ) || (ghosttyGotoSplitLeftShortcut.map { matchDirectionalShortcut(event: event, shortcut: $0, arrowGlyph: "←", arrowKeyCode: 123) } ?? false) {
            workspaceManager?.movePaneFocus(direction: .left)
#if DEBUG
            recordGotoSplitMoveIfNeeded(direction: .left)
#endif
            return true
        }
        if matchDirectionalShortcut(
            event: event,
            shortcut: KeyboardShortcutSettings.shortcut(for: .focusRight),
            arrowGlyph: "→",
            arrowKeyCode: 124
        ) || (ghosttyGotoSplitRightShortcut.map { matchDirectionalShortcut(event: event, shortcut: $0, arrowGlyph: "→", arrowKeyCode: 124) } ?? false) {
            workspaceManager?.movePaneFocus(direction: .right)
#if DEBUG
            recordGotoSplitMoveIfNeeded(direction: .right)
#endif
            return true
        }
        if matchDirectionalShortcut(
            event: event,
            shortcut: KeyboardShortcutSettings.shortcut(for: .focusUp),
            arrowGlyph: "↑",
            arrowKeyCode: 126
        ) || (ghosttyGotoSplitUpShortcut.map { matchDirectionalShortcut(event: event, shortcut: $0, arrowGlyph: "↑", arrowKeyCode: 126) } ?? false) {
            workspaceManager?.movePaneFocus(direction: .up)
#if DEBUG
            recordGotoSplitMoveIfNeeded(direction: .up)
#endif
            return true
        }
        if matchDirectionalShortcut(
            event: event,
            shortcut: KeyboardShortcutSettings.shortcut(for: .focusDown),
            arrowGlyph: "↓",
            arrowKeyCode: 125
        ) || (ghosttyGotoSplitDownShortcut.map { matchDirectionalShortcut(event: event, shortcut: $0, arrowGlyph: "↓", arrowKeyCode: 125) } ?? false) {
            workspaceManager?.movePaneFocus(direction: .down)
#if DEBUG
            recordGotoSplitMoveIfNeeded(direction: .down)
#endif
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .toggleSplitZoom)) {
            _ = workspaceManager?.toggleFocusedSplitZoom()
#if DEBUG
            recordGotoSplitZoomIfNeeded()
#endif
            return true
        }

        // Split actions: Cmd+D / Cmd+Shift+D
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .splitRight)) {
#if DEBUG
            dlog("shortcut.action name=splitRight \(debugShortcutRouteSnapshot(event: event))")
#endif
            if shouldSuppressSplitShortcutForTransientTerminalFocusState(direction: .right) {
                return true
            }
            _ = performSplitShortcut(
                direction: .right,
                preferredWindow: event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
            )
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .splitDown)) {
#if DEBUG
            dlog("shortcut.action name=splitDown \(debugShortcutRouteSnapshot(event: event))")
#endif
            if shouldSuppressSplitShortcutForTransientTerminalFocusState(direction: .down) {
                return true
            }
            _ = performSplitShortcut(
                direction: .down,
                preferredWindow: event.window ?? NSApp.keyWindow ?? NSApp.mainWindow
            )
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .splitBrowserRight)) {
#if DEBUG
            dlog("shortcut.action name=splitBrowserRight \(debugShortcutRouteSnapshot(event: event))")
#endif
            _ = performBrowserSplitShortcut(direction: .right)
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .splitBrowserDown)) {
#if DEBUG
            dlog("shortcut.action name=splitBrowserDown \(debugShortcutRouteSnapshot(event: event))")
#endif
            _ = performBrowserSplitShortcut(direction: .down)
            return true
        }

        // Surface navigation (legacy Ctrl+Tab support)
        if matchTabShortcut(event: event, shortcut: StoredShortcut(key: "\t", command: false, shift: false, option: false, control: true)) {
            workspaceManager?.selectNextSurface()
            return true
        }
        if matchTabShortcut(event: event, shortcut: StoredShortcut(key: "\t", command: false, shift: true, option: false, control: true)) {
            workspaceManager?.selectPreviousSurface()
            return true
        }

        // New surface: Cmd+T
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .newSurface)) {
            workspaceManager?.newSurfaceAskingMachine()
            return true
        }

        // New agent: Option+Cmd+A (the A button's plain left-click)
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .newAgent)) {
#if DEBUG
            dlog("shortcut.action name=newAgent \(debugShortcutRouteSnapshot(event: event))")
#endif
            launchDefaultAgentForActiveWorkspace(preferredWindow: event.window)
            return true
        }

        // Open browser: Cmd+Shift+L
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .openBrowser)) {
            _ = openBrowserAndFocusAddressBar(insertAtEnd: true)
            return true
        }

        // Safari defaults:
        // - Option+Command+I => Show/Toggle Web Inspector
        // - Option+Command+C => Show JavaScript Console
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .toggleBrowserDeveloperTools)) {
#if DEBUG
            logDeveloperToolsShortcutSnapshot(phase: "toggle.pre", event: event)
#endif
            let didHandle = workspaceManager?.toggleDeveloperToolsFocusedBrowser() ?? false
#if DEBUG
            logDeveloperToolsShortcutSnapshot(phase: "toggle.post", event: event, didHandle: didHandle)
            DispatchQueue.main.async { [weak self] in
                self?.logDeveloperToolsShortcutSnapshot(phase: "toggle.tick", didHandle: didHandle)
            }
#endif
            if !didHandle { NSSound.beep() }
            return true
        }

        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .showBrowserJavaScriptConsole)) {
#if DEBUG
            logDeveloperToolsShortcutSnapshot(phase: "console.pre", event: event)
#endif
            let didHandle = workspaceManager?.showJavaScriptConsoleFocusedBrowser() ?? false
#if DEBUG
            logDeveloperToolsShortcutSnapshot(phase: "console.post", event: event, didHandle: didHandle)
            DispatchQueue.main.async { [weak self] in
                self?.logDeveloperToolsShortcutSnapshot(phase: "console.tick", didHandle: didHandle)
            }
#endif
            if !didHandle { NSSound.beep() }
            return true
        }

        // Focus browser address bar: Cmd+L
        if matchShortcut(
            event: event,
            shortcut: StoredShortcut(key: "l", command: true, shift: false, option: false, control: false)
        ) {
            if let focusedPanel = workspaceManager?.focusedBrowserPanel {
                focusBrowserAddressBar(in: focusedPanel)
                return true
            }

            if let browserAddressBarFocusedPanelId,
               focusBrowserAddressBar(panelId: browserAddressBarFocusedPanelId) {
                return true
            }

            if openBrowserAndFocusAddressBar(insertAtEnd: true) != nil {
                return true
            }
        }

        #if DEBUG
        logBrowserZoomShortcutTrace(stage: "probe", event: event, flags: flags, chars: chars)
        #endif
        let zoomAction = browserZoomShortcutAction(
            flags: flags,
            chars: chars,
            keyCode: event.keyCode,
            literalChars: event.characters
        )
        #if DEBUG
        logBrowserZoomShortcutTrace(stage: "match", event: event, flags: flags, chars: chars, action: zoomAction)
        #endif
        if let action = zoomAction, let manager = workspaceManager {
            let handled: Bool
            switch action {
            case .zoomIn:
                handled = manager.zoomInFocusedBrowser() || manager.zoomInFocusedMarkdown()
            case .zoomOut:
                handled = manager.zoomOutFocusedBrowser() || manager.zoomOutFocusedMarkdown()
            case .reset:
                handled = manager.resetZoomFocusedBrowser() || manager.resetZoomFocusedMarkdown()
            }
            #if DEBUG
            logBrowserZoomShortcutTrace(
                stage: "dispatch",
                event: event,
                flags: flags,
                chars: chars,
                action: action,
                handled: handled
            )
            #endif
            return handled
        }
        #if DEBUG
        if zoomAction != nil, workspaceManager == nil {
            logBrowserZoomShortcutTrace(
                stage: "dispatch.noManager",
                event: event,
                flags: flags,
                chars: chars,
                action: zoomAction,
                handled: false
            )
        }
        #endif

        // ⌘[ / ⌘] (or a mouse remapped to them): the focused browser or
        // markdown panel, else the one under the pointer. Last, so an
        // operator's own ⌘[ / ⌘] binding above still wins.
        if let direction = PanelHistoryDirection.commandBracket(event),
           !firstResponderIsForeignWebView(),
           let manager = workspaceManager {
            let window = mainWindowForShortcutEvent(event)
            return manager.navigatePanelHistory(
                direction,
                pointer: window.map { historyPointerUnderMouse(in: $0) } ?? .none,
                preferPointer: false
            )
        }

        return false
    }

    private func shouldSuppressSplitShortcutForTransientTerminalFocusState(direction: SplitDirection) -> Bool {
        guard let workspaceManager,
              let workspace = workspaceManager.selectedWorkspace,
              let focusedPanelId = workspace.focusedPanelId,
              let terminalPanel = workspace.terminalPanel(for: focusedPanelId) else {
            return false
        }

        let hostedView = terminalPanel.hostedView
        let hostedSize = hostedView.bounds.size
        let hostedHiddenInHierarchy = hostedView.isHiddenOrHasHiddenAncestor
        let hostedAttachedToWindow = terminalPanel.surface.isViewInWindow
        let firstResponderIsWindow = NSApp.keyWindow?.firstResponder is NSWindow

        let shouldSuppress = shouldSuppressSplitShortcutForTransientTerminalFocusInputs(
            firstResponderIsWindow: firstResponderIsWindow,
            hostedSize: hostedSize,
            hostedHiddenInHierarchy: hostedHiddenInHierarchy,
            hostedAttachedToWindow: hostedAttachedToWindow
        )
        guard shouldSuppress else { return false }

        workspaceManager.reconcileFocusedPanelFromFirstResponderForKeyboard()

#if DEBUG
        let directionLabel: String
        switch direction {
        case .left: directionLabel = "left"
        case .right: directionLabel = "right"
        case .up: directionLabel = "up"
        case .down: directionLabel = "down"
        }
        let firstResponderType = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        dlog(
            "split.shortcut suppressed dir=\(directionLabel) reason=transient_focus_state " +
            "fr=\(firstResponderType) hidden=\(hostedHiddenInHierarchy ? 1 : 0) " +
            "attached=\(hostedAttachedToWindow ? 1 : 0) " +
            "frame=\(String(format: "%.1fx%.1f", hostedSize.width, hostedSize.height))"
        )
#endif
        return true
    }

#if DEBUG
    private func logBrowserZoomShortcutTrace(
        stage: String,
        event: NSEvent,
        flags: NSEvent.ModifierFlags,
        chars: String,
        action: BrowserZoomShortcutAction? = nil,
        handled: Bool? = nil
    ) {
        guard browserZoomShortcutTraceCandidate(
            flags: flags,
            chars: chars,
            keyCode: event.keyCode,
            literalChars: event.characters
        ) else {
            return
        }

        let keyWindow = NSApp.keyWindow
        let firstResponderType = keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let panel = workspaceManager?.focusedBrowserPanel
        let panelToken = panel.map { String($0.id.uuidString.prefix(8)) } ?? "nil"
        let panelZoom = panel?.webView.pageZoom ?? -1
        var line =
            "zoom.shortcut stage=\(stage) event=\(NSWindow.keyDescription(event)) " +
            "chars='\(chars)' flags=\(browserZoomShortcutTraceFlagsString(flags)) " +
            "action=\(browserZoomShortcutTraceActionString(action)) keyWin=\(keyWindow?.windowNumber ?? -1) " +
            "fr=\(firstResponderType) panel=\(panelToken) zoom=\(String(format: "%.3f", panelZoom)) " +
            "addrBarId=\(browserAddressBarFocusedPanelId?.uuidString.prefix(8) ?? "nil")"
        if let handled {
            line += " handled=\(handled ? 1 : 0)"
        }
        dlog(line)
    }

    private func browserFocusStateSnapshot() -> String {
        let selected = workspaceManager?.selectedWorkspaceId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        let focused = workspaceManager?.selectedWorkspace?.focusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        let addressBar = browserAddressBarFocusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        let keyWindow = NSApp.keyWindow?.windowNumber ?? -1
        let firstResponderType = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        return "selected=\(selected) focused=\(focused) addr=\(addressBar) keyWin=\(keyWindow) fr=\(firstResponderType)"
    }

    private func redactedDebugURL(_ url: URL?) -> String {
        guard let url else { return "nil" }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "<invalid>"
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? "<redacted>"
    }
#endif

    @discardableResult
    private func focusBrowserAddressBar(panelId: UUID) -> Bool {
        guard let workspaceManager,
              let workspace = workspaceManager.selectedWorkspace,
              let panel = workspace.browserPanel(for: panelId) else {
#if DEBUG
            dlog(
                "browser.focus.addressBar.route panel=\(panelId.uuidString.prefix(5)) " +
                "result=miss \(browserFocusStateSnapshot())"
            )
#endif
            return false
        }
#if DEBUG
        dlog(
            "browser.focus.addressBar.route panel=\(panel.id.uuidString.prefix(5)) " +
            "workspace=\(workspace.id.uuidString.prefix(5)) result=hit \(browserFocusStateSnapshot())"
        )
#endif
        workspace.focusPanel(panel.id)
#if DEBUG
        let focusedAfter = workspace.focusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        dlog(
            "browser.focus.addressBar.route panel=\(panel.id.uuidString.prefix(5)) " +
            "workspace=\(workspace.id.uuidString.prefix(5)) focusedAfter=\(focusedAfter)"
        )
#endif
        focusBrowserAddressBar(in: panel)
        return true
    }

    @discardableResult
    func openBrowserAndFocusAddressBar(url: URL? = nil, insertAtEnd: Bool = false) -> UUID? {
        let preferredProfileID =
            workspaceManager?.focusedBrowserPanel?.profileID
            ?? workspaceManager?.selectedWorkspace?.preferredBrowserProfileID
        guard let panelId = workspaceManager?.openBrowser(
            url: url,
            preferredProfileID: preferredProfileID,
            insertAtEnd: insertAtEnd
        ) else {
#if DEBUG
            dlog(
                "browser.focus.openAndFocus result=open_failed insertAtEnd=\(insertAtEnd ? 1 : 0) " +
                "url=\(redactedDebugURL(url)) \(browserFocusStateSnapshot())"
            )
#endif
            return nil
        }
#if DEBUG
        dlog(
            "browser.focus.openAndFocus result=open_ok panel=\(panelId.uuidString.prefix(5)) " +
            "insertAtEnd=\(insertAtEnd ? 1 : 0) url=\(redactedDebugURL(url))"
        )
#endif
#if DEBUG
        let didFocus = focusBrowserAddressBar(panelId: panelId)
        dlog(
            "browser.focus.openAndFocus result=focus_request panel=\(panelId.uuidString.prefix(5)) " +
            "focused=\(didFocus ? 1 : 0) \(browserFocusStateSnapshot())"
        )
#else
        _ = focusBrowserAddressBar(panelId: panelId)
#endif
        return panelId
    }

    private func focusBrowserAddressBar(in panel: BrowserPanel) {
#if DEBUG
        let requestId = panel.requestAddressBarFocus()
        dlog(
            "browser.focus.addressBar.request panel=\(panel.id.uuidString.prefix(5)) " +
            "request=\(requestId.uuidString.prefix(8)) \(browserFocusStateSnapshot())"
        )
#else
        _ = panel.requestAddressBarFocus()
#endif
        browserAddressBarFocusedPanelId = panel.id
#if DEBUG
        dlog(
            "browser.focus.addressBar.sticky panel=\(panel.id.uuidString.prefix(5)) " +
            "request=\(requestId.uuidString.prefix(8)) \(browserFocusStateSnapshot())"
        )
#endif
        NotificationCenter.default.post(name: .browserFocusAddressBar, object: panel.id)
#if DEBUG
        dlog(
            "browser.focus.addressBar.notify panel=\(panel.id.uuidString.prefix(5)) " +
            "request=\(requestId.uuidString.prefix(8))"
        )
#endif
    }

    func focusedBrowserAddressBarPanelId() -> UUID? {
        browserAddressBarFocusedPanelId
    }

    private func focusedBrowserAddressBarPanelIdForShortcutEvent(_ event: NSEvent) -> UUID? {
        guard let panelId = browserAddressBarFocusedPanelId else { return nil }

        guard let context = preferredMainWindowContextForShortcutRouting(event: event) else {
#if DEBUG
            dlog(
                "browser.focus.addressBar.shortcutContext panel=\(panelId.uuidString.prefix(5)) " +
                "accepted=0 reason=no_context event=\(NSWindow.keyDescription(event))"
            )
#endif
            return nil
        }

        guard let workspace = context.workspaceManager.selectedWorkspace else {
#if DEBUG
            dlog(
                "browser.focus.addressBar.shortcutContext panel=\(panelId.uuidString.prefix(5)) " +
                "accepted=0 reason=no_workspace event=\(NSWindow.keyDescription(event))"
            )
#endif
            return nil
        }

        guard workspace.browserPanel(for: panelId) != nil else {
#if DEBUG
            dlog(
                "browser.focus.addressBar.shortcutContext panel=\(panelId.uuidString.prefix(5)) " +
                "accepted=0 reason=panel_not_in_workspace workspace=\(workspace.id.uuidString.prefix(5)) " +
                "event=\(NSWindow.keyDescription(event))"
            )
#endif
            return nil
        }

#if DEBUG
        dlog(
            "browser.focus.addressBar.shortcutContext panel=\(panelId.uuidString.prefix(5)) " +
            "accepted=1 workspace=\(workspace.id.uuidString.prefix(5)) event=\(NSWindow.keyDescription(event))"
        )
#endif
        return panelId
    }

    @discardableResult
    func requestBrowserAddressBarFocus(panelId: UUID) -> Bool {
        focusBrowserAddressBar(panelId: panelId)
    }

    private func shouldBypassAppShortcutForFocusedBrowserAddressBar(
        hasFocusedAddressBar: Bool,
        flags: NSEvent.ModifierFlags,
        chars: String
    ) -> Bool {
        guard hasFocusedAddressBar else { return false }
        let normalizedFlags = browserOmnibarNormalizedModifierFlags(flags)
        let isCommandOrControlOnly = normalizedFlags == [.command] || normalizedFlags == [.control]
        guard isCommandOrControlOnly else { return false }
        let shouldBypass = chars == "n" || chars == "p"
#if DEBUG
        if shouldBypass {
            let panelToken = browserAddressBarFocusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
            dlog(
                "browser.focus.addressBar.shortcutBypass panel=\(panelToken) " +
                "chars=\(chars) flags=\(normalizedFlags.rawValue)"
            )
        }
#endif
        return shouldBypass
    }

    private func dispatchBrowserOmnibarSelectionMove(delta: Int) {
        guard delta != 0 else { return }
        guard let panelId = browserAddressBarFocusedPanelId else { return }
#if DEBUG
        dlog(
            "browser.focus.omnibar.selectionMove panel=\(panelId.uuidString.prefix(5)) " +
            "delta=\(delta) repeatKey=\(browserOmnibarRepeatKeyCode.map(String.init) ?? "nil")"
        )
#endif
        NotificationCenter.default.post(
            name: .browserMoveOmnibarSelection,
            object: panelId,
            userInfo: ["delta": delta]
        )
    }

    private func startBrowserOmnibarSelectionRepeatIfNeeded(keyCode: UInt16, delta: Int) {
        guard delta != 0 else { return }
        guard browserAddressBarFocusedPanelId != nil else {
#if DEBUG
            dlog(
                "browser.focus.omnibar.repeat.start key=\(keyCode) delta=\(delta) " +
                "result=skip_no_focused_address_bar"
            )
#endif
            return
        }

        if browserOmnibarRepeatKeyCode == keyCode, browserOmnibarRepeatDelta == delta {
#if DEBUG
            let panelToken = browserAddressBarFocusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
            dlog(
                "browser.focus.omnibar.repeat.start panel=\(panelToken) " +
                "key=\(keyCode) delta=\(delta) result=reuse"
            )
#endif
            return
        }

        stopBrowserOmnibarSelectionRepeat()
        browserOmnibarRepeatKeyCode = keyCode
        browserOmnibarRepeatDelta = delta
#if DEBUG
        let panelToken = browserAddressBarFocusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        dlog(
            "browser.focus.omnibar.repeat.start panel=\(panelToken) " +
            "key=\(keyCode) delta=\(delta) result=armed"
        )
#endif

        let start = DispatchWorkItem { [weak self] in
            self?.scheduleBrowserOmnibarSelectionRepeatTick()
        }
        browserOmnibarRepeatStartWorkItem = start
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: start)
    }

    private func scheduleBrowserOmnibarSelectionRepeatTick() {
        browserOmnibarRepeatStartWorkItem = nil
        guard browserAddressBarFocusedPanelId != nil else {
#if DEBUG
            dlog("browser.focus.omnibar.repeat.tick result=stop_no_focused_address_bar")
#endif
            stopBrowserOmnibarSelectionRepeat()
            return
        }
        guard browserOmnibarRepeatKeyCode != nil else { return }

#if DEBUG
        let panelToken = browserAddressBarFocusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        dlog(
            "browser.focus.omnibar.repeat.tick panel=\(panelToken) " +
            "delta=\(browserOmnibarRepeatDelta)"
        )
#endif
        dispatchBrowserOmnibarSelectionMove(delta: browserOmnibarRepeatDelta)

        let tick = DispatchWorkItem { [weak self] in
            self?.scheduleBrowserOmnibarSelectionRepeatTick()
        }
        browserOmnibarRepeatTickWorkItem = tick
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.055, execute: tick)
    }

    private func stopBrowserOmnibarSelectionRepeat() {
#if DEBUG
        let previousKeyCode = browserOmnibarRepeatKeyCode
        let previousDelta = browserOmnibarRepeatDelta
#endif
        browserOmnibarRepeatStartWorkItem?.cancel()
        browserOmnibarRepeatTickWorkItem?.cancel()
        browserOmnibarRepeatStartWorkItem = nil
        browserOmnibarRepeatTickWorkItem = nil
        browserOmnibarRepeatKeyCode = nil
        browserOmnibarRepeatDelta = 0
#if DEBUG
        if previousKeyCode != nil || previousDelta != 0 {
            dlog(
                "browser.focus.omnibar.repeat.stop key=\(previousKeyCode.map(String.init) ?? "nil") " +
                "delta=\(previousDelta)"
            )
        }
#endif
    }

    private func handleBrowserOmnibarSelectionRepeatLifecycleEvent(_ event: NSEvent) {
        guard browserOmnibarRepeatKeyCode != nil else { return }

        switch event.type {
        case .keyUp:
            if event.keyCode == browserOmnibarRepeatKeyCode {
#if DEBUG
                dlog(
                    "browser.focus.omnibar.repeat.lifecycle event=keyUp key=\(event.keyCode) " +
                    "action=stop"
                )
#endif
                stopBrowserOmnibarSelectionRepeat()
            }
        case .flagsChanged:
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if !flags.contains(.command) {
#if DEBUG
                dlog(
                    "browser.focus.omnibar.repeat.lifecycle event=flagsChanged " +
                    "flags=\(flags.rawValue) action=stop"
                )
#endif
                stopBrowserOmnibarSelectionRepeat()
            }
        default:
            break
        }
    }

    private func isLikelyWebInspectorResponder(_ responder: NSResponder?) -> Bool {
        guard let responder else { return false }
        let responderType = String(describing: type(of: responder))
        if responderType.contains("WKInspector") {
            return true
        }
        guard let view = responder as? NSView else { return false }
        var node: NSView? = view
        var hops = 0
        while let current = node, hops < 64 {
            if String(describing: type(of: current)).contains("WKInspector") {
                return true
            }
            node = current.superview
            hops += 1
        }
        return false
    }

#if DEBUG
    private func developerToolsShortcutProbeKind(event: NSEvent) -> String? {
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .toggleBrowserDeveloperTools)) {
            return "toggle.configured"
        }
        if matchShortcut(event: event, shortcut: KeyboardShortcutSettings.shortcut(for: .showBrowserJavaScriptConsole)) {
            return "console.configured"
        }

        let chars = (event.charactersIgnoringModifiers ?? "").lowercased()
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.command, .option] {
            if chars == "i" || event.keyCode == 34 {
                return "toggle.literal"
            }
            if chars == "c" || event.keyCode == 8 {
                return "console.literal"
            }
        }
        return nil
    }

    private func logDeveloperToolsShortcutSnapshot(
        phase: String,
        event: NSEvent? = nil,
        didHandle: Bool? = nil
    ) {
        let keyWindow = NSApp.keyWindow
        let firstResponder = keyWindow?.firstResponder
        let firstResponderType = firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let firstResponderPtr = firstResponder.map { String(describing: Unmanaged.passUnretained($0).toOpaque()) } ?? "nil"
        let eventDescription = event.map(NSWindow.keyDescription) ?? "none"
        if let browser = workspaceManager?.focusedBrowserPanel {
            var line =
                "browser.devtools shortcut=\(phase) panel=\(browser.id.uuidString.prefix(5)) " +
                "\(browser.debugDeveloperToolsStateSummary()) \(browser.debugDeveloperToolsGeometrySummary()) " +
                "keyWin=\(keyWindow?.windowNumber ?? -1) fr=\(firstResponderType)@\(firstResponderPtr) event=\(eventDescription)"
            if let didHandle {
                line += " handled=\(didHandle ? 1 : 0)"
            }
            dlog(line)
            return
        }
        var line =
            "browser.devtools shortcut=\(phase) panel=nil keyWin=\(keyWindow?.windowNumber ?? -1) " +
            "fr=\(firstResponderType)@\(firstResponderPtr) event=\(eventDescription)"
        if let didHandle {
            line += " handled=\(didHandle ? 1 : 0)"
        }
        dlog(line)
    }
#endif

    private func prepareFocusedBrowserDevToolsForSplit(directionLabel: String) {
        guard let browser = workspaceManager?.focusedBrowserPanel else { return }
        guard browser.shouldPreserveWebViewAttachmentDuringTransientHide() else { return }
        guard let keyWindow = NSApp.keyWindow else { return }
        guard isLikelyWebInspectorResponder(keyWindow.firstResponder) else { return }

        let beforeResponder = keyWindow.firstResponder
        let movedToWebView = keyWindow.makeFirstResponder(browser.webView)
        let movedToNil = movedToWebView ? false : keyWindow.makeFirstResponder(nil)

        #if DEBUG
        let beforeType = beforeResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let beforePtr = beforeResponder.map { String(describing: Unmanaged.passUnretained($0).toOpaque()) } ?? "nil"
        let afterResponder = keyWindow.firstResponder
        let afterType = afterResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let afterPtr = afterResponder.map { String(describing: Unmanaged.passUnretained($0).toOpaque()) } ?? "nil"
        dlog(
            "split.shortcut inspector.preflight dir=\(directionLabel) panel=\(browser.id.uuidString.prefix(5)) " +
            "before=\(beforeType)@\(beforePtr) after=\(afterType)@\(afterPtr) " +
            "moveWeb=\(movedToWebView ? 1 : 0) moveNil=\(movedToNil ? 1 : 0) \(browser.debugDeveloperToolsStateSummary())"
        )
        #endif
    }

    @discardableResult
    func performSplitShortcut(direction: SplitDirection, preferredWindow: NSWindow? = nil) -> Bool {
        let targetWindow = preferredWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        let terminalContext = focusedTerminalShortcutContext(preferredWindow: targetWindow)
        _ = synchronizeActiveMainWindowContext(preferredWindow: targetWindow)

        let directionLabel: String
        switch direction {
        case .left: directionLabel = "left"
        case .right: directionLabel = "right"
        case .up: directionLabel = "up"
        case .down: directionLabel = "down"
        }

        #if DEBUG
        let keyWindow = NSApp.keyWindow
        let firstResponder = keyWindow?.firstResponder
        let firstResponderType = firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let firstResponderPtr = firstResponder.map { String(describing: Unmanaged.passUnretained($0).toOpaque()) } ?? "nil"
        let firstResponderWindow: Int = {
            if let v = firstResponder as? NSView {
                return v.window?.windowNumber ?? -1
            }
            if let w = firstResponder as? NSWindow {
                return w.windowNumber
            }
            return -1
        }()
        let splitContext = "keyWin=\(keyWindow?.windowNumber ?? -1) mainWin=\(NSApp.mainWindow?.windowNumber ?? -1) fr=\(firstResponderType)@\(firstResponderPtr) frWin=\(firstResponderWindow)"
        if let browser = workspaceManager?.focusedBrowserPanel {
            let webWindow = browser.webView.window?.windowNumber ?? -1
            let webSuperview = browser.webView.superview.map { String(describing: Unmanaged.passUnretained($0).toOpaque()) } ?? "nil"
            dlog("split.shortcut dir=\(directionLabel) pre panel=\(browser.id.uuidString.prefix(5)) \(browser.debugDeveloperToolsStateSummary()) webWin=\(webWindow) webSuper=\(webSuperview) \(splitContext)")
        } else {
            dlog("split.shortcut dir=\(directionLabel) pre panel=nil \(splitContext)")
        }
        #endif

        prepareFocusedBrowserDevToolsForSplit(directionLabel: directionLabel)
        let didCreateSplit: Bool = {
            if let terminalContext {
                return terminalContext.workspaceManager.createSplit(
                    workspaceId: terminalContext.workspaceId,
                    surfaceId: terminalContext.panelId,
                    direction: direction
                ) != nil
            }
            return workspaceManager?.createSplit(direction: direction) != nil
        }()
#if DEBUG
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            let keyWindow = NSApp.keyWindow
            let firstResponder = keyWindow?.firstResponder
            let firstResponderType = firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            let firstResponderPtr = firstResponder.map { String(describing: Unmanaged.passUnretained($0).toOpaque()) } ?? "nil"
            let firstResponderWindow: Int = {
                if let v = firstResponder as? NSView {
                    return v.window?.windowNumber ?? -1
                }
                if let w = firstResponder as? NSWindow {
                    return w.windowNumber
                }
                return -1
            }()
            let splitContext = "keyWin=\(keyWindow?.windowNumber ?? -1) mainWin=\(NSApp.mainWindow?.windowNumber ?? -1) fr=\(firstResponderType)@\(firstResponderPtr) frWin=\(firstResponderWindow)"
            if let browser = self?.workspaceManager?.focusedBrowserPanel {
                let webWindow = browser.webView.window?.windowNumber ?? -1
                let webSuperview = browser.webView.superview.map { String(describing: Unmanaged.passUnretained($0).toOpaque()) } ?? "nil"
                dlog("split.shortcut dir=\(directionLabel) post panel=\(browser.id.uuidString.prefix(5)) \(browser.debugDeveloperToolsStateSummary()) webWin=\(webWindow) webSuper=\(webSuperview) \(splitContext)")
            } else {
                dlog("split.shortcut dir=\(directionLabel) post panel=nil \(splitContext)")
            }
        }
        recordGotoSplitSplitIfNeeded(direction: direction)
#endif
        return didCreateSplit
    }

    @discardableResult
    func performBrowserSplitShortcut(direction: SplitDirection) -> Bool {
        _ = synchronizeActiveMainWindowContext(preferredWindow: NSApp.keyWindow ?? NSApp.mainWindow)

        #if DEBUG
        let directionLabel: String
        switch direction {
        case .left: directionLabel = "left"
        case .right: directionLabel = "right"
        case .up: directionLabel = "up"
        case .down: directionLabel = "down"
        }
        let selectedTabBefore = workspaceManager?.selectedWorkspaceId?.uuidString.prefix(5) ?? "nil"
        let focusedPanelBefore = workspaceManager?.selectedWorkspace?.focusedPanelId?.uuidString.prefix(5) ?? "nil"
        dlog(
            "split.browser.shortcut pre dir=\(directionLabel) " +
            "tab=\(selectedTabBefore) focusedPanel=\(focusedPanelBefore)"
        )
        #endif

        guard let panelId = workspaceManager?.createBrowserSplit(direction: direction) else {
            #if DEBUG
            dlog("split.browser.shortcut failed dir=\(directionLabel)")
            #endif
            return false
        }

        #if DEBUG
        let selectedTabAfter = workspaceManager?.selectedWorkspaceId?.uuidString.prefix(5) ?? "nil"
        let focusedPanelAfter = workspaceManager?.selectedWorkspace?.focusedPanelId?.uuidString.prefix(5) ?? "nil"
        dlog(
            "split.browser.shortcut post dir=\(directionLabel) " +
            "created=\(panelId.uuidString.prefix(5)) tab=\(selectedTabAfter) focusedPanel=\(focusedPanelAfter)"
        )
        #endif

        _ = focusBrowserAddressBar(panelId: panelId)
        return true
    }

    /// Allow AppKit-backed browser surfaces (WKWebView) to route non-menu shortcuts
    /// through the same app-level shortcut handler used by the local key monitor.
    @discardableResult
    func handleBrowserSurfaceKeyEquivalent(_ event: NSEvent) -> Bool {
        handleWebPanelKeyEquivalent(event)
    }

    /// Shared by browser and read-only markdown web views. Does not infer a
    /// browser panel from the first responder or alter socket focus policy.
    @discardableResult
    func handleWebPanelKeyEquivalent(_ event: NSEvent) -> Bool {
        handleCustomShortcut(event: event, operatorIntent: true)
    }

    @discardableResult
    func requestRenameWorkspaceViaCommandPalette(preferredWindow: NSWindow? = nil) -> Bool {
        let targetWindow = preferredWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        requestCommandPaletteRenameWorkspace(
            preferredWindow: targetWindow,
            source: "shortcut.renameWorkspace"
        )
        return true
    }

#if DEBUG
    // Debug/test hook: allow socket-driven shortcut simulation to reuse the same shortcut routing
    // logic as the local NSEvent monitor, without relying on AppKit event monitor behavior for
    // synthetic NSEvents.
    func debugHandleCustomShortcut(event: NSEvent) -> Bool {
        handleCustomShortcut(event: event)
    }

    // Debug/test hook: mirrors local monitor routing (keyDown + keyUp lifecycle).
    func debugHandleShortcutMonitorEvent(event: NSEvent) -> Bool {
        if event.type == .keyDown {
            return handleCustomShortcut(event: event)
        }
        handleBrowserOmnibarSelectionRepeatLifecycleEvent(event)
        return clearEscapeSuppressionForKeyUp(event: event, consumeIfSuppressed: true)
    }

    func debugMarkCommandPaletteOpenPending(window: NSWindow) {
        markCommandPaletteOpenRequested(for: window)
    }

    @discardableResult
    func debugSetCommandPalettePendingOpenAge(window: NSWindow, age: TimeInterval) -> Bool {
        guard let windowId = mainWindowId(for: window) else { return false }
        commandPalettePendingOpenByWindowId[windowId] = true
        commandPaletteRecentRequestAtByWindowId[windowId] = ProcessInfo.processInfo.systemUptime - max(age, 0)
        return true
    }

    // Test hook: remap a window context under a detached window key so direct
    // ObjectIdentifier(window) lookups fail and fallback logic is exercised.
    @discardableResult
    func debugInjectWindowContextKeyMismatch(windowId: UUID) -> Bool {
        guard let context = mainWindowContexts.values.first(where: { $0.windowId == windowId }),
              let window = context.window ?? windowForMainWindowId(windowId) else {
            return false
        }

        let detachedWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 16, height: 16),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        debugDetachedContextWindows.append(detachedWindow)

        let contextKeys = mainWindowContexts.compactMap { key, value in
            value === context ? key : nil
        }
        for key in contextKeys {
            mainWindowContexts.removeValue(forKey: key)
        }
        mainWindowContexts[ObjectIdentifier(detachedWindow)] = context
        context.window = window
        return true
    }
#endif

    private func findStaticText(in view: NSView, equals text: String) -> Bool {
        if let field = view as? NSTextField, field.stringValue == text {
            return true
        }
        for subview in view.subviews {
            if findStaticText(in: subview, equals: text) {
                return true
            }
        }
        return false
    }

    /// Match a shortcut against an event, handling normal keys.
    private func matchShortcut(event: NSEvent, shortcut: StoredShortcut) -> Bool {
        // Some keys can include extra flags (e.g. .function) depending on the responder chain.
        // Strip those for consistent matching across first responders (terminal, WebKit, etc).
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        guard flags == shortcut.modifierFlags else { return false }

        let shortcutKey = shortcut.key.lowercased()
        if shortcutKey == "\r" {
            return event.keyCode == 36 || event.keyCode == 76
        }

        let eventCharsIgnoringModifiers = event.charactersIgnoringModifiers
        if shortcutCharacterMatches(
            eventCharacter: eventCharsIgnoringModifiers,
            shortcutKey: shortcutKey,
            applyShiftSymbolNormalization: flags.contains(.shift),
            eventKeyCode: event.keyCode
        ) {
            return true
        }

        // For command-based shortcuts, trust AppKit's layout-aware characters when present.
        // Keep this strict for letter shortcuts to avoid physical-key collisions across layouts,
        // while still allowing keyCode fallback for digit/punctuation shortcuts on non-US layouts.
        let hasEventChars = !(eventCharsIgnoringModifiers?.isEmpty ?? true)
        if hasEventChars,
           flags.contains(.command),
           !flags.contains(.control),
           shortcutKey.count == 1,
           let scalar = shortcutKey.unicodeScalars.first,
           CharacterSet.letters.contains(scalar) {
            return false
        }

        // Match using the current keyboard layout so Command shortcuts stay character-based
        // across layouts (QWERTY, Dvorak, etc.) instead of being tied to ANSI physical keys.
        let layoutCharacter = shortcutLayoutCharacterProvider(event.keyCode, event.modifierFlags)
        if shortcutCharacterMatches(
            eventCharacter: layoutCharacter,
            shortcutKey: shortcutKey,
            applyShiftSymbolNormalization: false,
            eventKeyCode: event.keyCode
        ) {
            return true
        }

        // Control-key combos can surface as ASCII control characters (e.g. Ctrl+H => backspace),
        // so keep ANSI keyCode fallback for control-modified shortcuts. For command shortcuts
        // only fall back to ANSI keyCodes when neither AppKit nor the active layout produced a
        // usable character: otherwise the physical-key match clobbers a working character match
        // on layouts where punctuation is remapped (e.g. JIS Cmd+Shift+[ misrouting to ]).
        //
        // Tradeoff: ANSI fallback is now gated on both event-character and layout-character
        // lookup failing. This fixes JIS Cmd+Shift+[ clobbering prevSurface (cmux#3061) but
        // means Cmd+punct on layouts where AppKit returns a non-matching character (e.g.
        // AZERTY Cmd+1 produces '&') will not fire the shortcut. Users on those layouts
        // should rebind via the keyboard shortcut settings. Validate manually on US, JIS,
        // AZERTY, and Dvorak before merge.
        let allowANSIKeyCodeFallback = flags.contains(.control)
            || (flags.contains(.command)
                && !flags.contains(.control)
                && !hasEventChars
                && (layoutCharacter?.isEmpty ?? true))
        if allowANSIKeyCodeFallback, let expectedKeyCode = keyCodeForShortcutKey(shortcutKey) {
            return event.keyCode == expectedKeyCode
        }
        return false
    }

    private func shortcutCharacterMatches(
        eventCharacter: String?,
        shortcutKey: String,
        applyShiftSymbolNormalization: Bool,
        eventKeyCode: UInt16
    ) -> Bool {
        guard let eventCharacter, !eventCharacter.isEmpty else { return false }
        if normalizedShortcutEventCharacter(
            eventCharacter,
            applyShiftSymbolNormalization: applyShiftSymbolNormalization,
            eventKeyCode: eventKeyCode
        ) == shortcutKey {
            return true
        }
        return false
    }

    private func normalizedShortcutEventCharacter(
        _ eventCharacter: String,
        applyShiftSymbolNormalization: Bool,
        eventKeyCode: UInt16
    ) -> String {
        let lowered = eventCharacter.lowercased()
        guard applyShiftSymbolNormalization else { return lowered }

        switch lowered {
        case "{": return "["
        case "}": return "]"
        case "<": return eventKeyCode == 43 ? "," : lowered // kVK_ANSI_Comma
        case ">": return eventKeyCode == 47 ? "." : lowered // kVK_ANSI_Period
        case "?": return "/"
        case ":": return ";"
        case "\"": return "'"
        case "|": return "\\"
        case "~": return "`"
        case "+": return "="
        case "_": return "-"
        case "!": return eventKeyCode == 18 ? "1" : lowered // kVK_ANSI_1
        case "@": return eventKeyCode == 19 ? "2" : lowered // kVK_ANSI_2
        case "#": return eventKeyCode == 20 ? "3" : lowered // kVK_ANSI_3
        case "$": return eventKeyCode == 21 ? "4" : lowered // kVK_ANSI_4
        case "%": return eventKeyCode == 23 ? "5" : lowered // kVK_ANSI_5
        case "^": return eventKeyCode == 22 ? "6" : lowered // kVK_ANSI_6
        case "&": return eventKeyCode == 26 ? "7" : lowered // kVK_ANSI_7
        case "*": return eventKeyCode == 28 ? "8" : lowered // kVK_ANSI_8
        case "(": return eventKeyCode == 25 ? "9" : lowered // kVK_ANSI_9
        case ")": return eventKeyCode == 29 ? "0" : lowered // kVK_ANSI_0
        default: return lowered
        }
    }

    private func keyCodeForShortcutKey(_ key: String) -> UInt16? {
        // Matches macOS ANSI key codes. This is intentionally limited to keys we
        // support in StoredShortcut/ghostty trigger translation.
        switch key {
        case "a": return 0   // kVK_ANSI_A
        case "s": return 1   // kVK_ANSI_S
        case "d": return 2   // kVK_ANSI_D
        case "f": return 3   // kVK_ANSI_F
        case "h": return 4   // kVK_ANSI_H
        case "g": return 5   // kVK_ANSI_G
        case "z": return 6   // kVK_ANSI_Z
        case "x": return 7   // kVK_ANSI_X
        case "c": return 8   // kVK_ANSI_C
        case "v": return 9   // kVK_ANSI_V
        case "b": return 11  // kVK_ANSI_B
        case "q": return 12  // kVK_ANSI_Q
        case "w": return 13  // kVK_ANSI_W
        case "e": return 14  // kVK_ANSI_E
        case "r": return 15  // kVK_ANSI_R
        case "y": return 16  // kVK_ANSI_Y
        case "t": return 17  // kVK_ANSI_T
        case "1": return 18  // kVK_ANSI_1
        case "2": return 19  // kVK_ANSI_2
        case "3": return 20  // kVK_ANSI_3
        case "4": return 21  // kVK_ANSI_4
        case "6": return 22  // kVK_ANSI_6
        case "5": return 23  // kVK_ANSI_5
        case "=": return 24  // kVK_ANSI_Equal
        case "9": return 25  // kVK_ANSI_9
        case "7": return 26  // kVK_ANSI_7
        case "-": return 27  // kVK_ANSI_Minus
        case "8": return 28  // kVK_ANSI_8
        case "0": return 29  // kVK_ANSI_0
        case "]": return 30  // kVK_ANSI_RightBracket
        case "o": return 31  // kVK_ANSI_O
        case "u": return 32  // kVK_ANSI_U
        case "[": return 33  // kVK_ANSI_LeftBracket
        case "i": return 34  // kVK_ANSI_I
        case "p": return 35  // kVK_ANSI_P
        case "l": return 37  // kVK_ANSI_L
        case "j": return 38  // kVK_ANSI_J
        case "'": return 39  // kVK_ANSI_Quote
        case "k": return 40  // kVK_ANSI_K
        case ";": return 41  // kVK_ANSI_Semicolon
        case "\\": return 42 // kVK_ANSI_Backslash
        case ",": return 43  // kVK_ANSI_Comma
        case "/": return 44  // kVK_ANSI_Slash
        case "n": return 45  // kVK_ANSI_N
        case "m": return 46  // kVK_ANSI_M
        case ".": return 47  // kVK_ANSI_Period
        case "`": return 50  // kVK_ANSI_Grave
        case "\r": return 36 // kVK_Return
        case "←": return 123 // kVK_LeftArrow
        case "→": return 124 // kVK_RightArrow
        case "↓": return 125 // kVK_DownArrow
        case "↑": return 126 // kVK_UpArrow
        default:
            return nil
        }
    }

    /// Match arrow key shortcuts using keyCode
    /// Arrow keys include .numericPad and .function in their modifierFlags, so strip those before comparing.
    private func matchArrowShortcut(event: NSEvent, shortcut: StoredShortcut, keyCode: UInt16) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function])
        return event.keyCode == keyCode && flags == shortcut.modifierFlags
    }

    /// Match tab key shortcuts using keyCode 48
    private func matchTabShortcut(event: NSEvent, shortcut: StoredShortcut) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        return event.keyCode == 48 && flags == shortcut.modifierFlags
    }

    /// Directional shortcuts default to arrow keys, but the shortcut recorder only supports letter/number keys.
    /// Support both so users can customize pane navigation (e.g. Cmd+Ctrl+H/J/K/L).
    private func matchDirectionalShortcut(
        event: NSEvent,
        shortcut: StoredShortcut,
        arrowGlyph: String,
        arrowKeyCode: UInt16
    ) -> Bool {
        if shortcut.key == arrowGlyph {
            return matchArrowShortcut(event: event, shortcut: shortcut, keyCode: arrowKeyCode)
        }
        return matchShortcut(event: event, shortcut: shortcut)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        updateController.validateMenuItem(item)
    }


    private func configureUserNotifications() {
        let actions = [
            UNNotificationAction(
                identifier: TerminalNotificationStore.actionShowIdentifier,
                title: "Show"
            )
        ]

        let category = UNNotificationCategory(
            identifier: TerminalNotificationStore.categoryIdentifier,
            actions: actions,
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories([category])
        center.delegate = self
    }

    private func disableNativeTabbingShortcut() {
        guard let menu = NSApp.mainMenu else { return }
        disableMenuItemShortcut(in: menu, action: #selector(NSWindow.toggleTabBar(_:)))
    }

    private func disableMenuItemShortcut(in menu: NSMenu, action: Selector) {
        for item in menu.items {
            if item.action == action {
                item.keyEquivalent = ""
                item.keyEquivalentModifierMask = []
                item.isEnabled = false
            }
            if let submenu = item.submenu {
                disableMenuItemShortcut(in: submenu, action: action)
            }
        }
    }

    private func installGhosttySettingsMenuItem() {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        let action = #selector(openGhosttySettingsFromMenu(_:))
        if appMenu.items.contains(where: { $0.action == action }) { return }

        let servicesIndex: Int
        if let servicesMenu = NSApp.servicesMenu,
           let found = appMenu.items.firstIndex(where: { $0.submenu === servicesMenu }) {
            servicesIndex = found
        } else if let found = appMenu.items.firstIndex(where: { $0.submenu?.title == "Services" || $0.title == "Services" }) {
            servicesIndex = found
        } else {
            return
        }

        let item = NSMenuItem(
            title: String(localized: "menu.app.ghosttySettings", defaultValue: "Ghostty Settings…"),
            action: action,
            keyEquivalent: ""
        )
        item.target = self
        appMenu.insertItem(item, at: servicesIndex + 1)
    }

    @objc private func openGhosttySettingsFromMenu(_ sender: Any?) {
        GhosttyApp.shared.openConfigurationInTextEdit()
    }

    private func scheduleLaunchServicesBundleRegistration(
        bundleURL: URL = Bundle.main.bundleURL.standardizedFileURL,
        scheduler: @escaping (@escaping @Sendable () -> Void) -> Void = AppDelegate.enqueueLaunchServicesRegistrationWork,
        register: @escaping (CFURL) -> OSStatus = { url in
            LSRegisterURL(url, true)
        },
        breadcrumb: @escaping (_ message: String, _ data: [String: Any]) -> Void = { message, data in
            sentryBreadcrumb(message, category: "startup", data: data)
        }
    ) {
        let normalizedURL = bundleURL.standardizedFileURL
        breadcrumb("launchservices.register.schedule", [
            "bundlePath": normalizedURL.path
        ])

        scheduler {
            let startedAt = CFAbsoluteTimeGetCurrent()
            let registerStatus = register(normalizedURL as CFURL)
            let durationMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())

            breadcrumb("launchservices.register.complete", [
                "bundlePath": normalizedURL.path,
                "status": Int(registerStatus),
                "durationMs": durationMs
            ])

            if registerStatus != noErr {
                NSLog("LaunchServices registration failed (status: \(registerStatus)) for \(normalizedURL.path)")
            }
        }
    }

#if DEBUG
    func scheduleLaunchServicesBundleRegistrationForTesting(
        bundleURL: URL,
        scheduler: @escaping (@escaping @Sendable () -> Void) -> Void,
        register: @escaping (CFURL) -> OSStatus,
        breadcrumb: @escaping (_ message: String, _ data: [String: Any]) -> Void = { _, _ in }
    ) {
        scheduleLaunchServicesBundleRegistration(
            bundleURL: bundleURL,
            scheduler: scheduler,
            register: register,
            breadcrumb: breadcrumb
        )
    }
#endif

    static func yieldToRunningInstanceIfNeeded() {
        // Keep the existing XCTest/app-under-test isolation. Packaged launch
        // regressions exercise this path without any test-only environment.
        guard !detectRunningUnderXCTest(ProcessInfo.processInfo.environment) else { return }
        guard let bundleId = Bundle.main.bundleIdentifier else { return }
        let current = NSRunningApplication.current
        let currentDescriptor = SingleInstancePolicy.ProcessDescriptor(
            pid: current.processIdentifier,
            bundleIdentifier: bundleId,
            launchDate: current.launchDate,
            isTerminated: false,
            isFinishedLaunching: current.isFinishedLaunching,
            executableURL: Bundle.main.executableURL,
            bundleExecutableURL: Bundle.main.executableURL
        )
        let applications = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
        let candidates = applications.map { app in
            SingleInstancePolicy.ProcessDescriptor(
                pid: app.processIdentifier,
                bundleIdentifier: app.bundleIdentifier,
                launchDate: app.launchDate,
                isTerminated: app.isTerminated,
                isFinishedLaunching: app.isFinishedLaunching,
                executableURL: app.executableURL,
                bundleExecutableURL: app.bundleURL.flatMap { Bundle(url: $0)?.executableURL }
            )
        }
        guard let incumbent = SingleInstancePolicy.incumbent(current: currentDescriptor, running: candidates),
              let app = applications.first(where: { $0.processIdentifier == incumbent.pid }),
              !app.isTerminated else { return }
        NSLog("instance.yield newcomer_pid=%d incumbent_pid=%d", current.processIdentifier, incumbent.pid)
        app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        // Do not run termination/autosave hooks for the newcomer's empty
        // session. The incumbent alone owns its PTYs and persistence state.
        Darwin._exit(0)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        handleNotificationResponse(response)
        completionHandler()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        var options: UNNotificationPresentationOptions = [.banner, .list]
        if notification.request.content.sound != nil {
            options.insert(.sound)
        }
        completionHandler(options)
    }

    private func handleNotificationResponse(_ response: UNNotificationResponse) {
        guard let workspaceIdString = response.notification.request.content.userInfo["tabId"] as? String,
              let workspaceId = UUID(uuidString: workspaceIdString) else {
            return
        }
        let surfaceId: UUID? = {
            guard let panelIdString = TerminalNotificationStore.panelIdString(
                fromUserInfo: response.notification.request.content.userInfo
            ) else {
                return nil
            }
            return UUID(uuidString: panelIdString)
        }()

        switch response.actionIdentifier {
        case UNNotificationDefaultActionIdentifier, TerminalNotificationStore.actionShowIdentifier:
            let notificationId: UUID? = {
                if let id = UUID(uuidString: response.notification.request.identifier) {
                    return id
                }
                if let idString = response.notification.request.content.userInfo["notificationId"] as? String,
                   let id = UUID(uuidString: idString) {
                    return id
                }
                return nil
            }()
            DispatchQueue.main.async {
                _ = self.openNotification(workspaceId: workspaceId, surfaceId: surfaceId, notificationId: notificationId)
            }
        case UNNotificationDismissActionIdentifier:
            DispatchQueue.main.async {
                if let notificationId = UUID(uuidString: response.notification.request.identifier) {
                    self.notificationStore?.markRead(id: notificationId)
                } else if let notificationIdString = response.notification.request.content.userInfo["notificationId"] as? String,
                          let notificationId = UUID(uuidString: notificationIdString) {
                    self.notificationStore?.markRead(id: notificationId)
                }
            }
        default:
            break
        }
    }

    private func installMainWindowKeyObserver() {
        guard windowKeyObserver == nil else { return }
        windowKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, let window = note.object as? NSWindow else { return }
            self.setActiveMainWindow(window)
        }
    }

    private func installBrowserAddressBarFocusObservers() {
        guard browserAddressBarFocusObserver == nil, browserAddressBarBlurObserver == nil else { return }

        browserAddressBarFocusObserver = NotificationCenter.default.addObserver(
            forName: .browserDidFocusAddressBar,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let panelId = notification.object as? UUID else { return }
            self.browserPanel(for: panelId)?.beginSuppressWebViewFocusForAddressBar()
            self.browserAddressBarFocusedPanelId = panelId
            self.stopBrowserOmnibarSelectionRepeat()
#if DEBUG
            dlog("addressBar FOCUS panelId=\(panelId.uuidString.prefix(8))")
#endif
        }

        browserAddressBarBlurObserver = NotificationCenter.default.addObserver(
            forName: .browserDidBlurAddressBar,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let panelId = notification.object as? UUID else { return }
            self.browserPanel(for: panelId)?.endSuppressWebViewFocusForAddressBar()
            if self.browserAddressBarFocusedPanelId == panelId {
                self.browserAddressBarFocusedPanelId = nil
                self.stopBrowserOmnibarSelectionRepeat()
#if DEBUG
                dlog("addressBar BLUR panelId=\(panelId.uuidString.prefix(8))")
#endif
            }
        }
    }

    private func browserPanel(for panelId: UUID) -> BrowserPanel? {
        return workspaceManager?.selectedWorkspace?.browserPanel(for: panelId)
    }

    private func setActiveMainWindow(_ window: NSWindow) {
        guard let context = contextForMainTerminalWindow(window) else { return }
        // c11 (C11H-197): the Window menu's Theme items follow the active window.
        WindowMenuState.shared.noteActiveWindow(context.windowId)
#if DEBUG
        let beforeManagerToken = debugManagerToken(workspaceManager)
#endif
        workspaceManager = context.workspaceManager
        sidebarState = context.sidebarState
        sidebarSelectionState = context.sidebarSelectionState
        TerminalController.shared.setActiveWorkspaceManager(context.workspaceManager)
        // C11-243: the key window's context is now resolvable.
        PanelSeenTracker.shared.refresh()
#if DEBUG
        dlog(
            "mainWindow.active window={\(debugWindowToken(window))} context={\(debugContextToken(context))} beforeMgr=\(beforeManagerToken) afterMgr=\(debugManagerToken(workspaceManager)) \(debugShortcutRouteSnapshot())"
        )
#endif
    }

    private func unregisterMainWindow(_ window: NSWindow) {
        // Keep geometry available as a fallback alongside the session snapshot.
        persistWindowGeometry(from: window)
        let closingWindowId = ObjectIdentifier(window)
        if !isTerminatingApp,
           let closingContext = mainWindowContexts[closingWindowId],
           !mainWindowContexts.contains(where: {
               $0.key != closingWindowId && $0.value.workspaceManager === closingContext.workspaceManager
           }) {
            for workspace in closingContext.workspaceManager.workspaces {
                PanelLineage.shared.captureFinalIdentity(Set(workspace.panels.keys), in: workspace)
            }
        }
        if !isTerminatingApp,
           mainWindowContexts.count == 1,
           mainWindowContexts[closingWindowId] != nil {
            persistLastWindowSnapshot()
        }
        guard let removed = unregisterMainWindowContext(for: window) else { return }
        // c11 (C11H-197): a window closed for good loses its name and theme;
        // Quit keeps them for the session snapshot.
        WindowGeometryEventMonitor.shared.forget(windowId: removed.windowId)
        if !isTerminatingApp {
            WindowAttributesStore.shared.forget(windowId: removed.windowId)
        }
        if !mainWindowContexts.values.contains(where: { $0.workspaceManager === removed.workspaceManager }) {
            // C11H-24: a window closed for good ends its hc sessions; Quit detaches.
            removed.workspaceManager.retireForWindowClose(endingSessions: !isTerminatingApp)
        }
        commandPaletteVisibilityByWindowId.removeValue(forKey: removed.windowId)
        commandPalettePendingOpenByWindowId.removeValue(forKey: removed.windowId)
        commandPaletteRecentRequestAtByWindowId.removeValue(forKey: removed.windowId)
        commandPaletteEscapeSuppressionByWindowId.remove(removed.windowId)
        commandPaletteEscapeSuppressionStartedAtByWindowId.removeValue(forKey: removed.windowId)
        commandPaletteSelectionByWindowId.removeValue(forKey: removed.windowId)
        commandPaletteSnapshotByWindowId.removeValue(forKey: removed.windowId)

        // Avoid stale notifications that can no longer be opened once the owning window is gone.
        HCHeldEndNotices.shared.capture()
        if let store = notificationStore {
            for workspace in removed.workspaceManager.workspaces {
                store.clearNotifications(forWorkspaceId: workspace.id)
            }
        }
        // C11H-417: a held end's notice moves to a window that remains, or waits for one.
        DispatchQueue.main.async { MainActor.assumeIsolated { HCHeldEndNotices.shared.reassert() } }

        // C11-243: a really closed window drops its panels' last-seen stamps. A
        // workspace move re-homes the workspace before this runs, so moved panels
        // are no longer in `removed.tabManager.tabs`.
        for workspace in removed.workspaceManager.workspaces {
            for panelId in workspace.panels.keys {
                PanelSeenTracker.shared.forget(panelId: panelId)
                MailboxBadgeStore.shared.forget(panelId: panelId)
            }
        }
        PanelSeenTracker.shared.refresh()

        if workspaceManager === removed.workspaceManager {
            // Repoint "active" pointers to any remaining main terminal window.
            let nextContext: MainWindowContext? = {
                if let keyWindow = NSApp.keyWindow,
                   let ctx = contextForMainTerminalWindow(keyWindow, reindex: false) {
                    return ctx
                }
                return mainWindowContexts.values.first
            }()

            if let nextContext {
                workspaceManager = nextContext.workspaceManager
                sidebarState = nextContext.sidebarState
                sidebarSelectionState = nextContext.sidebarSelectionState
                TerminalController.shared.setActiveWorkspaceManager(nextContext.workspaceManager)
            } else {
                workspaceManager = nil
                sidebarState = nil
                sidebarSelectionState = nil
                TerminalController.shared.setActiveWorkspaceManager(nil)
            }
        }

        // During app termination we already persisted a full snapshot (with scrollback)
        // in applicationShouldTerminate/applicationWillTerminate. Saving again here would
        // overwrite it as windows tear down one-by-one, dropping closed windows and replay.
        if Self.shouldPersistSnapshotOnWindowUnregister(isTerminatingApp: isTerminatingApp) {
            _ = saveSessionSnapshot(
                includeScrollback: false,
                removeWhenEmpty: Self.shouldRemoveSnapshotWhenNoWindowsRemainOnWindowUnregister(
                    isTerminatingApp: isTerminatingApp
                )
            )
        }
    }

    /// c11's frontmost visible main window, whether or not c11 is active.
    func frontmostMainWindow() -> NSWindow? {
        NSApp.orderedWindows.first { $0.isVisible && isMainTerminalWindow($0) }
    }

    private func isMainTerminalWindow(_ window: NSWindow) -> Bool {
        if mainWindowContexts[ObjectIdentifier(window)] != nil {
            return true
        }
        guard let raw = window.identifier?.rawValue else { return false }
        return raw == "cmux.main" || raw.hasPrefix("cmux.main.")
    }

    private func contextContainingWorkspaceId(_ workspaceId: UUID) -> MainWindowContext? {
        for context in mainWindowContexts.values {
            if context.workspaceManager.workspaces.contains(where: { $0.id == workspaceId }) {
                return context
            }
        }
        return nil
    }

    /// Returns the `TabManager` that owns `tabId`, if any.
    func workspaceManagerFor(workspaceId: UUID) -> WorkspaceManager? {
        contextContainingWorkspaceId(workspaceId)?.workspaceManager
    }

    func externalPanelLinkDestination(_ target: PanelLinkTarget) -> ExternalPanelLinkDestination? {
        let workspace: Workspace
        let panelID: UUID?
        switch target {
        case .panel(let id):
            guard let located = workspaceContainingPanel(panelId: id) else { return nil }
            workspace = located.workspace
            panelID = id
        case .workspace(let id):
            guard let manager = workspaceManagerFor(workspaceId: id),
                  let found = manager.workspaces.first(where: { $0.id == id }) else { return nil }
            workspace = found
            panelID = nil
        }
        guard let context = contextContainingWorkspaceId(workspace.id),
              (context.window ?? mainWindow(for: context.windowId)) != nil else { return nil }
        return ExternalPanelLinkDestination(target: target, workspaceID: workspace.id,
            workspaceTitle: PanelLinkFormat.sanitizedTitle(workspace.customTitle ?? workspace.title),
            panelTitle: panelID.map { PanelLinkFormat(kind: .panel, id: $0,
                title: workspace.panelTitle(panelId: $0) ?? "").title })
    }

    /// Reached from native in-app link activation or explicit outside-link
    /// confirmation. This is the only outside-originated workspace-switch path:
    /// the URL alone has no authority, and confirmation grants no agent power.
    /// Socket commands keep their existing workspace-switch prohibition.
    @discardableResult
    func openPanelLink(_ target: PanelLinkTarget, cause: String = "panel_link") -> Bool {
        FocusHistoryStore.shared.withExplicitJump {
            let jump = performOpenPanelLink(target, cause: cause)
            // C11H-349: every exit is one operator_jump line. The link's caller
            // shows its own notice when the jump fails.
            finishOperatorJump(jump.outcome, source: .panelLink, presentation: jump.presentation,
                               workspaceID: jump.workspaceID, panelID: jump.panelID, notifiesFailure: false)
            return jump.outcome == .opened
        }
    }

    private struct PanelLinkJump {
        var outcome: OperatorJumpOutcome
        var presentation: OperatorJumpPresentation? = nil
        var workspaceID: UUID?
        var panelID: UUID?
    }

    private func performOpenPanelLink(_ target: PanelLinkTarget, cause: String) -> PanelLinkJump {
        let requestedAt = FlashRequestTime()
        let workspaceID: UUID
        let explicitPanelID: UUID?
        switch target {
        case .panel(let id):
            guard SocketCommandContext.current == nil else { return PanelLinkJump(outcome: .refused, panelID: id) }
            guard let located = workspaceContainingPanel(panelId: id) else {
                return PanelLinkJump(outcome: .missingPanel, panelID: id)
            }
            workspaceID = located.workspace.id
            explicitPanelID = id
        case .workspace(let id):
            guard SocketCommandContext.current == nil else { return PanelLinkJump(outcome: .refused, workspaceID: id) }
            workspaceID = id
            explicitPanelID = nil
        }
        // Resolve everything before changing selection, zoom or window order.
        guard let context = contextContainingWorkspaceId(workspaceID),
              let workspace = context.workspaceManager.workspaces.first(where: { $0.id == workspaceID }) else {
            return PanelLinkJump(outcome: .missingWorkspace, workspaceID: workspaceID, panelID: explicitPanelID)
        }
        guard let window = context.window ?? mainWindow(for: context.windowId) else {
            return PanelLinkJump(outcome: .missingWindow, workspaceID: workspaceID, panelID: explicitPanelID)
        }
        let panelID = explicitPanelID ?? workspace.focusedPanelId
        if let panelID, workspace.panels[panelID] == nil {
            return PanelLinkJump(outcome: .missingPanel, workspaceID: workspaceID, panelID: panelID)
        }
        let manager = context.workspaceManager
        let alreadyFocused = manager.selectedWorkspaceId == workspaceID &&
            workspace.focusedPanelId == panelID && window.isKeyWindow
        var presentation: OperatorJumpPresentation?
        if !alreadyFocused {
            workspace.clearSplitZoom()
            context.sidebarSelectionState.selection = .tabs
            // Select the destination before revealing the workspace. Otherwise
            // its previous browser can enqueue an omnibar request on reveal.
            if let panelID { workspace.focusPanel(panelID) }
            // C11H-349: on another display, the window comes to the operator.
            presentation = presentWindowForOperatorJump(window, windowID: context.windowId)
            // The presentation above raised and activated; no second, queued activation.
            manager.focusWorkspace(workspaceID, surfaceId: panelID, suppressFlash: true, cause: cause,
                                   activatesApp: false)
            guard manager.selectedWorkspaceId == workspaceID else {
                return PanelLinkJump(outcome: .focusFailed, presentation: presentation,
                                     workspaceID: workspaceID, panelID: panelID)
            }
            manager.requestSidebarReveal(workspaceId: workspaceID)
            // focusPanel can briefly focus the area's previous selected panel
            // before selecting its new one. Cancel competing requests after
            // those synchronous focus callbacks, before the reveal is painted.
            for case let browser as BrowserPanel in workspace.panels.values where browser.id != panelID {
                browser.cancelPendingAddressBarFocusForPanelLink()
            }
        }
        // C11H-246: following a panel link is the operator opening it.
        if let panelID {
            TerminalNotificationStore.shared.dismissFlagNotificationForOperatorOpen(workspaceId: workspaceID, surfaceId: panelID)
        }
        // Selection's queued restoration/acknowledgment is the same as a sidebar
        // visit. Do not use the notification jump's additional mark-read path.
        // Let the selection's queued restoration run before starting the pulse.
        // Forcing a synchronous whole-window paint here delays both renderers;
        // their normal display pass paints the destination and its pulse together.
        DispatchQueue.main.async { [weak manager, weak workspace, weak window] in
            guard let manager, let workspace, let window,
                  manager.selectedWorkspaceId == workspaceID, window.isKeyWindow,
                  let panelID, workspace.focusedPanelId == panelID,
                  workspace.panels[panelID] != nil,
                  !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            workspace.triggerFocusFlash(
                panelId: panelID, appearance: FlashAppearance.current(envelope: .paneRing),
                source: cause, requestedAt: requestedAt
            )
        }
        return PanelLinkJump(outcome: .opened, presentation: presentation, workspaceID: workspaceID, panelID: panelID)
    }

    /// Shared exact-target resolver for Feed UI and socket focus intent. No active-tab fallback.
    func resolveFeedTarget(_ target: AttentionOrder.Target) -> (WorkspaceManager, Workspace)? {
        guard let manager = workspaceManagerFor(workspaceId: target.workspaceID),
              let workspace = manager.workspaces.first(where: { $0.id == target.workspaceID }),
              workspace.panels[target.panelID] != nil else { return nil }
        return (manager, workspace)
    }

    @discardableResult
    func selectFeedTarget(_ target: AttentionOrder.Target, cause: String = "jump") -> Bool {
        guard let (manager, workspace) = resolveFeedTarget(target) else { return false }
        manager.selectWorkspace(workspace, cause: cause)
        guard manager.selectedWorkspaceId == workspace.id else { return false }
        // C11H-262: a workspace switch queues a restore of that workspace's
        // remembered panel for the next main-loop turn. Remember the target, or
        // the restore lands the jump on whatever panel was focused there last.
        manager.rememberFocusedSurface(workspaceId: workspace.id, surfaceId: target.panelID)
        workspace.focusPanel(target.panelID)
        return true
    }

    /// - Parameter notifiesFailure: a jump to one named target says so on the
    ///   operator's display when it cannot land. A jump that tries a list of
    ///   candidates in turn does not, since the next candidate may open.
    private func openAttentionTarget(_ target: AttentionOrder.Target, notificationID: UUID?, cause: String = "jump",
                                     notifiesFailure: Bool = false) -> Bool {
        openAttentionTargetOutcome(target, notificationID: notificationID, cause: cause,
                                   notifiesFailure: notifiesFailure) == .opened
    }

    private func openAttentionTargetOutcome(_ target: AttentionOrder.Target, notificationID: UUID?,
                                            cause: String = "jump", notifiesFailure: Bool = false) -> OperatorJumpOutcome {
        FocusHistoryStore.shared.withExplicitJump {
            let (outcome, presentation) = performOpenAttentionTarget(target, notificationID: notificationID, cause: cause)
            finishOperatorJump(outcome, source: .attention, presentation: presentation,
                               workspaceID: target.workspaceID, panelID: target.panelID, notifiesFailure: notifiesFailure)
            return outcome
        }
    }

    private func performOpenAttentionTarget(
        _ target: AttentionOrder.Target, notificationID: UUID?, cause: String
    ) -> (OperatorJumpOutcome, OperatorJumpPresentation?) {
        guard let context = contextContainingWorkspaceId(target.workspaceID) else { return (.missingWorkspace, nil) }
        guard let window = context.window ?? NSApp.windows.first(where: {
                  $0.identifier?.rawValue == "cmux.main.\(context.windowId.uuidString)"
              }) else { return (.missingWindow, nil) }
        // The context holds the workspace, so only the panel can be gone.
        guard let (manager, workspace) = resolveFeedTarget(target) else { return (.missingPanel, nil) }
        workspace.clearSplitZoom()
        guard selectFeedTarget(target, cause: cause) else {
            return (SocketCommandContext.current == nil ? .focusFailed : .refused, nil)
        }
        // C11H-246: an attention jump (Flagged Agents, the menu-bar list,
        // jump to latest unread) names its panel.
        manager.acknowledgeOperatorOpen(workspaceId: target.workspaceID, panelId: target.panelID)
        context.sidebarSelectionState.selection = .tabs
        manager.requestSidebarReveal(workspaceId: target.workspaceID)
        // Only the explicit user jump raises the owning window, after validating
        // both IDs. C11H-349: on another display, the window comes to the operator.
        let presentation = presentWindowForOperatorJump(window, windowID: context.windowId)
        if let notificationID, let notificationStore {
            markReadIfFocused(notificationId: notificationID, workspaceId: target.workspaceID,
                              surfaceId: target.panelID, workspaceManager: manager, notificationStore: notificationStore)
        }
#if DEBUG
        recordJumpUnreadFocusFromModelIfNeeded(workspaceManager: manager, workspaceId: target.workspaceID,
                                              expectedSurfaceId: target.panelID)
#endif
        // C11H-228: the operator opening a panel that showed something while
        // they were away opens those viewers beside it. Only the operator's
        // own open does; an agent's request context never does.
        if SocketCommandContext.current == nil {
            ShowAwayShows.shared.operatorOpened(panel: target.panelID)
        }
        return (.opened, presentation)
    }

    func updateSurfaceDirectoryFromGhosttyAction(workspaceId: UUID, surfaceId: UUID, directory: String) {
        let owningManager = workspaceManagerFor(workspaceId: workspaceId) ?? workspaceManager
        owningManager?.updateSurfaceDirectory(
            workspaceId: workspaceId,
            surfaceId: surfaceId,
            directory: directory
        )
    }

    func closeMainWindowContainingWorkspaceId(_ workspaceId: UUID) {
        guard let context = contextContainingWorkspaceId(workspaceId) else { return }
        let expectedIdentifier = "cmux.main.\(context.windowId.uuidString)"
        let window: NSWindow? = context.window ?? NSApp.windows.first(where: { $0.identifier?.rawValue == expectedIdentifier })
        // Reached when the last workspace closes (already confirmed, or had
        // nothing to confirm) or the last shell exited, so no second prompt.
        if let window { closeMainWindowWithoutPrompt(window) }
    }

    /// A notification click, the Done button, the notifications list or menu.
    /// C11H-349: the jump lands where the operator is looking, or says on their
    /// display why it could not; either way one `operator_jump` line is logged.
    @discardableResult
    func openNotification(workspaceId: UUID, surfaceId: UUID?, notificationId: UUID?) -> Bool {
        FocusHistoryStore.shared.withExplicitJump {
            let (outcome, presentation) = performOpenNotification(
                workspaceId: workspaceId, surfaceId: surfaceId, notificationId: notificationId)
            finishOperatorJump(outcome, source: .notification, presentation: presentation,
                               workspaceID: workspaceId, panelID: surfaceId, notifiesFailure: true)
            return outcome == .opened
        }
    }

    private func performOpenNotification(
        workspaceId: UUID, surfaceId: UUID?, notificationId: UUID?
    ) -> (OperatorJumpOutcome, OperatorJumpPresentation?) {
#if DEBUG
        let isJumpUnreadUITest = ProcessInfo.processInfo.environment["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1"
        if isJumpUnreadUITest {
            writeJumpUnreadTestData([
                "jumpUnreadOpenCalled": "1",
                "jumpUnreadOpenWorkspaceId": workspaceId.uuidString,
                "jumpUnreadOpenTabId": surfaceId?.uuidString ?? "",
            ])
        }
#endif
        guard let context = contextContainingWorkspaceId(workspaceId) else {
#if DEBUG
            recordMultiWindowNotificationOpenFailureIfNeeded(
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                notificationId: notificationId,
                reason: "missing_context"
            )
#endif
#if DEBUG
            if isJumpUnreadUITest {
                writeJumpUnreadTestData(["jumpUnreadOpenContextFound": "0", "jumpUnreadOpenUsedFallback": "1"])
            }
#endif
            let result = openNotificationFallback(workspaceId: workspaceId, surfaceId: surfaceId, notificationId: notificationId)
#if DEBUG
            if isJumpUnreadUITest {
                writeJumpUnreadTestData(["jumpUnreadOpenResult": result.0 == .opened ? "1" : "0"])
            }
#endif
            return result
        }
#if DEBUG
        if isJumpUnreadUITest {
            writeJumpUnreadTestData(["jumpUnreadOpenContextFound": "1", "jumpUnreadOpenUsedFallback": "0"])
        }
#endif
        return openNotificationInContext(context, workspaceId: workspaceId, surfaceId: surfaceId, notificationId: notificationId)
    }

    private func openNotificationInContext(
        _ context: MainWindowContext, workspaceId: UUID, surfaceId: UUID?, notificationId: UUID?
    ) -> (OperatorJumpOutcome, OperatorJumpPresentation?) {
        // This path raises the window before it selects, so a socket-adopted palette
        // session is refused here, ahead of any raise.
        if context.workspaceManager.selectedWorkspaceId != workspaceId,
           context.workspaceManager.refuseSocketWorkspaceSelection(target: workspaceId) { return (.refused, nil) }
        let expectedIdentifier = "cmux.main.\(context.windowId.uuidString)"
        let window: NSWindow? = context.window ?? NSApp.windows.first(where: { $0.identifier?.rawValue == expectedIdentifier })
        guard let window else {
#if DEBUG
            recordMultiWindowNotificationOpenFailureIfNeeded(
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                notificationId: notificationId,
                reason: "missing_window expectedIdentifier=\(expectedIdentifier)"
            )
#endif
            return (.missingWindow, nil)
        }
        // C11H-349: a closed panel moves no window; the operator is told. (A
        // closed workspace has no context and takes the fallback.)
        if let surfaceId,
           context.workspaceManager.workspaces.first(where: { $0.id == workspaceId })?.panels[surfaceId] == nil {
            return (.missingPanel, nil)
        }

        context.sidebarSelectionState.selection = .tabs
        // C11H-349: on another display, the window comes to the operator.
        let presentation = presentWindowForOperatorJump(window, windowID: context.windowId)
        guard context.workspaceManager.focusTabFromNotification(workspaceId, surfaceId: surfaceId) else {
#if DEBUG
            recordMultiWindowNotificationOpenFailureIfNeeded(
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                notificationId: notificationId,
                reason: "focus_failed"
            )
            if ProcessInfo.processInfo.environment["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
                writeJumpUnreadTestData(["jumpUnreadOpenResult": "0"])
            }
#endif
            return (.focusFailed, presentation)
        }

#if DEBUG
        // UI test support: Jump-to-unread asserts that the correct workspace/panel is focused.
        // Recording via first-responder can be flaky on the VM, so verify focus via the model.
        recordJumpUnreadFocusFromModelIfNeeded(
            workspaceManager: context.workspaceManager,
            workspaceId: workspaceId,
            expectedSurfaceId: surfaceId
        )
#endif

        if let notificationId, let store = notificationStore {
            markReadIfFocused(
                notificationId: notificationId,
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                workspaceManager: context.workspaceManager,
                notificationStore: store
            )
        }

#if DEBUG
        recordMultiWindowNotificationFocusIfNeeded(
            windowId: context.windowId,
            workspaceId: workspaceId,
            surfaceId: surfaceId,
            sidebarSelection: context.sidebarSelectionState.selection
        )
        if ProcessInfo.processInfo.environment["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
            writeJumpUnreadTestData(["jumpUnreadOpenInContext": "1", "jumpUnreadOpenResult": "1"])
        }
#endif
        return (.opened, presentation)
    }

    private func openNotificationFallback(
        workspaceId: UUID, surfaceId: UUID?, notificationId: UUID?
    ) -> (OperatorJumpOutcome, OperatorJumpPresentation?) {
        // If the owning window context hasn't been registered yet, fall back to the "active" window.
        guard let workspaceManager else {
#if DEBUG
            if ProcessInfo.processInfo.environment["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
                writeJumpUnreadTestData(["jumpUnreadFallbackFail": "missing_tabManager"])
            }
#endif
            return (.missingWindow, nil)
        }
        guard workspaceManager.workspaces.contains(where: { $0.id == workspaceId }) else {
#if DEBUG
            if ProcessInfo.processInfo.environment["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
                writeJumpUnreadTestData(["jumpUnreadFallbackFail": "tab_not_in_active_manager"])
            }
#endif
            return (.missingWorkspace, nil)
        }
        guard let window = (NSApp.keyWindow ?? NSApp.windows.first(where: { isMainTerminalWindow($0) })) else {
#if DEBUG
            if ProcessInfo.processInfo.environment["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
                writeJumpUnreadTestData(["jumpUnreadFallbackFail": "missing_window"])
            }
#endif
            return (.missingWindow, nil)
        }

        sidebarSelectionState?.selection = .tabs
        let presentation = presentWindowForOperatorJump(window, windowID: mainWindowId(for: window))
        guard workspaceManager.focusTabFromNotification(workspaceId, surfaceId: surfaceId) else {
#if DEBUG
            if ProcessInfo.processInfo.environment["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
                writeJumpUnreadTestData([
                    "jumpUnreadFallbackFail": "focus_failed",
                    "jumpUnreadOpenResult": "0",
                ])
            }
#endif
            return (.focusFailed, presentation)
        }

#if DEBUG
        recordJumpUnreadFocusFromModelIfNeeded(
            workspaceManager: workspaceManager,
            workspaceId: workspaceId,
            expectedSurfaceId: surfaceId
        )
#endif

        if let notificationId, let store = notificationStore {
            markReadIfFocused(
                notificationId: notificationId,
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                workspaceManager: workspaceManager,
                notificationStore: store
            )
        }
#if DEBUG
        if ProcessInfo.processInfo.environment["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
            writeJumpUnreadTestData(["jumpUnreadOpenInFallback": "1", "jumpUnreadOpenResult": "1"])
        }
#endif
        return (.opened, presentation)
    }

#if DEBUG
    private func recordJumpUnreadFocusFromModelIfNeeded(
        workspaceManager: WorkspaceManager,
        workspaceId: UUID,
        expectedSurfaceId: UUID?
    ) {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" else { return }
        guard let expectedSurfaceId else { return }

        // Ensure the expectation is armed even if the view doesn't become first responder.
        armJumpUnreadFocusRecord(workspaceId: workspaceId, surfaceId: expectedSurfaceId)

        if workspaceManager.selectedWorkspaceId == workspaceId,
           workspaceManager.focusedSurfaceId(for: workspaceId) == expectedSurfaceId {
            recordJumpUnreadFocusIfExpected(workspaceId: workspaceId, surfaceId: expectedSurfaceId)
            return
        }

        var resolved = false
        var observers: [NSObjectProtocol] = []
        var cancellables: [AnyCancellable] = []

        func cleanup() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            cancellables.forEach { $0.cancel() }
            cancellables.removeAll()
        }

        @MainActor
        func finishIfFocused() {
            guard !resolved else { return }
            guard workspaceManager.selectedWorkspaceId == workspaceId,
                  workspaceManager.focusedSurfaceId(for: workspaceId) == expectedSurfaceId else {
                return
            }
            resolved = true
            cleanup()
            self.recordJumpUnreadFocusIfExpected(workspaceId: workspaceId, surfaceId: expectedSurfaceId)
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidFocusSurface,
            object: nil,
            queue: .main
        ) { note in
            guard let surfaceId = note.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID,
                  surfaceId == expectedSurfaceId else { return }
            Task { @MainActor in finishIfFocused() }
        })
        cancellables.append(workspaceManager.$storedSelectedWorkspaceId.sink { _ in
            Task { @MainActor in finishIfFocused() }
        })
        if let workspace = workspaceManager.workspaces.first(where: { $0.id == workspaceId }) {
            cancellables.append(workspace.$panels
                .map { _ in () }
                .sink { _ in
                    Task { @MainActor in finishIfFocused() }
                })
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            Task { @MainActor in
                guard !resolved else { return }
                cleanup()
            }
        }
        Task { @MainActor in finishIfFocused() }
    }
#endif

    func tabTitle(for workspaceId: UUID) -> String? {
        if let context = contextContainingWorkspaceId(workspaceId) {
            return context.workspaceManager.workspaces.first(where: { $0.id == workspaceId })?.title
        }
        return workspaceManager?.workspaces.first(where: { $0.id == workspaceId })?.title
    }

    /// C11H-349: makes a jump's window key and front and activates c11. A test
    /// swaps in a recorder so no test process activates itself.
    var operatorJumpRaise: (NSWindow) -> Void = { window in
        window.makeKeyAndOrderFront(nil)
        // Improve reliability across Spaces / when other helper panels are key.
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
    }

    /// C11H-349: raises the window holding an operator's jump target where the
    /// operator will see it. A window on another display comes to the
    /// operator's display, same size and centred; one on another Space comes to
    /// the active Space; one in full screen on another display is raised there.
    /// A socket request never raises or moves a window (nil).
    private func presentWindowForOperatorJump(_ window: NSWindow, windowID: UUID?) -> OperatorJumpPresentation? {
        guard !TerminalController.shouldSuppressSocketCommandActivation() else { return nil }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        let displays = Self.currentDisplayGeometry()
        let mainHeight = NSScreen.screens.first?.frame.maxY ?? 0
        let frame = DisplayArrangement.topLeft(fromAppKit: window.frame, mainScreenHeight: mainHeight)
        let windowDisplay = DisplayArrangement.display(for: frame, in: displays)
        let operatorDisplay = operatorJumpDisplay(displays: displays, mainHeight: mainHeight)
        let isFullScreen = window.styleMask.contains(.fullScreen)
        let placement = OperatorJumpPlacement.plan(
            window: frame, windowDisplay: windowDisplay, operatorDisplay: operatorDisplay,
            isFullScreen: isFullScreen, minSize: window.minSize
        )
        let behavior = window.collectionBehavior
        let movesSpace = !window.isOnActiveSpace && !isFullScreen && !behavior.contains(.canJoinAllSpaces)
        if movesSpace {
            // Making the window key brings it to the active Space, instead of
            // leaving it on a Space the operator is not looking at.
            window.collectionBehavior = behavior.union(.moveToActiveSpace)
            operatorJumpRaise(window)
        }
        if case .moveToDisplay(let target) = placement {
            window.setFrame(DisplayArrangement.appKit(fromTopLeft: target, mainScreenHeight: mainHeight),
                            display: true, animate: false)
        }
        operatorJumpRaise(window)
        if movesSpace {
            DispatchQueue.main.async { [weak window] in window?.collectionBehavior = behavior }
        }
        return OperatorJumpPresentation(
            placement: placement, movedToActiveSpace: movesSpace, windowID: windowID,
            fromDisplay: windowDisplay?.displayID, operatorDisplay: operatorDisplay?.displayID,
            windowDisplayName: windowDisplay?.name
        )
    }

    /// C11H-349: the display the operator is on: the one holding the c11
    /// window they were last working in, else the pointer's.
    private func operatorJumpDisplay(displays: [DisplayGeometry], mainHeight: CGFloat) -> DisplayGeometry? {
        let active = activeMainWindowIdForMenu().flatMap { mainWindow(for: $0) }
        let mouse = NSEvent.mouseLocation
        return OperatorJumpPlacement.operatorDisplay(
            activeWindowFrame: active.map { DisplayArrangement.topLeft(fromAppKit: $0.frame, mainScreenHeight: mainHeight) },
            pointer: CGPoint(x: mouse.x, y: mainHeight - mouse.y),
            displays: displays
        )
    }

    /// C11H-349: every operator jump ends here: one `operator_jump` line in
    /// hc-diagnostics.log (release builds too), and a notice on the operator's
    /// display when it could not land or opened in full screen elsewhere.
    private func finishOperatorJump(
        _ outcome: OperatorJumpOutcome,
        source: OperatorJumpSource,
        presentation: OperatorJumpPresentation?,
        workspaceID: UUID?,
        panelID: UUID?,
        notifiesFailure: Bool
    ) {
        HCDiagnosticRecorder.shared.recordOperatorJump(
            source: source, outcome: outcome, presentation: presentation,
            workspaceID: workspaceID, panelID: panelID
        )
        guard SocketCommandContext.current == nil else { return }
        let message: String?
        if outcome == .opened, presentation?.placement == .fullScreenElsewhere {
            let display = presentation?.windowDisplayName ?? ""
            message = String(localized: "operatorJump.hud.fullScreenElsewhere",
                             defaultValue: "Opened in full screen on \(display)")
        } else {
            message = notifiesFailure ? outcome.operatorMessage : nil
        }
        guard let message else { return }
        showOperatorJumpNotice(message, operatorDisplayID: presentation?.operatorDisplay)
    }

    /// C11H-349: a candidate walk (a Flagged button, jump to latest unread)
    /// tells the operator once when every target it tried failed.
    private func noticeFailedAttentionWalk(_ lastFailure: OperatorJumpOutcome?) {
        guard SocketCommandContext.current == nil, let message = lastFailure?.operatorMessage else { return }
        showOperatorJumpNotice(message, operatorDisplayID: nil)
    }

    private func showOperatorJumpNotice(_ message: String, operatorDisplayID: UInt32?) {
        CopyConfirmationHUD.show(message: message, style: .notice,
                                 anchor: operatorJumpNoticeAnchor(operatorDisplayID: operatorDisplayID))
    }

    /// Where a jump notice appears: at the pointer when the operator's display
    /// is the pointer's, else in the upper middle of the operator's display.
    /// A jump that raised a window passes the display it found before the
    /// raise: by now the target may be the key window, on its own display.
    private func operatorJumpNoticeAnchor(operatorDisplayID: UInt32?) -> NSPoint? {
        let displays = Self.currentDisplayGeometry()
        let mainHeight = NSScreen.screens.first?.frame.maxY ?? 0
        guard let display = operatorDisplayID.flatMap({ id in displays.first { $0.displayID == id } })
                ?? operatorJumpDisplay(displays: displays, mainHeight: mainHeight) else { return nil }
        let mouse = NSEvent.mouseLocation
        if display.frame.contains(CGPoint(x: mouse.x, y: mainHeight - mouse.y)) { return nil }
        let visible = DisplayArrangement.appKit(fromTopLeft: display.visibleFrame, mainScreenHeight: mainHeight)
        return NSPoint(x: visible.midX, y: visible.midY + visible.height / 4)
    }

    private func bringToFront(_ window: NSWindow) {
        guard !TerminalController.shouldSuppressSocketCommandActivation() else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        // Improve reliability across Spaces / when other helper panels are key.
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
    }

    private func markReadIfFocused(
        notificationId: UUID,
        workspaceId: UUID,
        surfaceId: UUID?,
        workspaceManager: WorkspaceManager,
        notificationStore: TerminalNotificationStore
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard workspaceManager.selectedWorkspaceId == workspaceId else { return }
            if let surfaceId {
                guard workspaceManager.focusedSurfaceId(for: workspaceId) == surfaceId else { return }
            }
            notificationStore.markRead(id: notificationId)
        }
    }

#if DEBUG
    private func recordMultiWindowNotificationOpenFailureIfNeeded(
        workspaceId: UUID,
        surfaceId: UUID?,
        notificationId: UUID?,
        reason: String
    ) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_MULTI_WINDOW_NOTIF_PATH"], !path.isEmpty else { return }

        let contextSummaries: [String] = mainWindowContexts.values.map { ctx in
            let workspaceIds = ctx.workspaceManager.workspaces.map { $0.id.uuidString }.joined(separator: ",")
            let hasWindow = (ctx.window != nil) ? "1" : "0"
            return "windowId=\(ctx.windowId.uuidString) hasWindow=\(hasWindow) tabs=[\(workspaceIds)]"
        }

        writeMultiWindowNotificationTestData([
            "focusToken": UUID().uuidString,
            "openFailureWorkspaceId": workspaceId.uuidString,
            "openFailureTabId": surfaceId?.uuidString ?? "",
            "openFailureNotificationId": notificationId?.uuidString ?? "",
            "openFailureReason": reason,
            "openFailureContexts": contextSummaries.joined(separator: "; "),
        ], at: path)
    }
#endif

}

@MainActor
final class MenuBarExtraController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu(title: "c11")
    private let notificationStore: TerminalNotificationStore
    private let attentionIndex: PanelAttentionIndex
    private let onShowMainWindow: () -> Void
    private let onShowNotifications: () -> Void
    private let onOpenNotification: (TerminalNotification) -> Void
    private let onOpenFlag: (PanelAttentionSnapshot) -> Void
    private let onJumpToLatestUnread: () -> Void
    private let onCheckForUpdates: () -> Void
    private let onOpenPreferences: () -> Void
    private let onQuitApp: () -> Void
    private let shortcutProvider: (KeyboardShortcutSettings.Action) -> StoredShortcut
    private var notificationsCancellable: AnyCancellable?
    private var attentionCancellable: AnyCancellable?
    private var signalCancellable: AnyCancellable?
    private var feedCancellable: AnyCancellable?
    private var feedSnapshot: FeedProjectionSnapshot
    private var refreshScheduled = false
    private var removedFromMenuBar = false
    private let buildHintTitle: String?

    private let stateHintItem = NSMenuItem(title: String(localized: "statusMenu.noUnread", defaultValue: "No unread notifications"), action: nil, keyEquivalent: "")
    private let buildHintItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let showMainWindowItem = NSMenuItem(title: String(localized: "statusMenu.showC11", defaultValue: "Show c11"), action: nil, keyEquivalent: "")
    private let notificationListSeparator = NSMenuItem.separator()
    private let notificationSectionSeparator = NSMenuItem.separator()
    private let showNotificationsItem = NSMenuItem(title: String(localized: "statusMenu.showNotifications", defaultValue: "Show Notifications"), action: nil, keyEquivalent: "")
    private let jumpToUnreadItem = NSMenuItem(title: String(localized: "statusMenu.jumpToLatestUnread", defaultValue: "Jump to Latest Unread"), action: nil, keyEquivalent: "")
    private let markAllReadItem = NSMenuItem(title: String(localized: "statusMenu.markAllRead", defaultValue: "Mark All Read"), action: nil, keyEquivalent: "")
    private let clearAllItem = NSMenuItem(title: String(localized: "statusMenu.clearAll", defaultValue: "Clear All"), action: nil, keyEquivalent: "")
    private let checkForUpdatesItem = NSMenuItem(title: String(localized: "menu.checkForUpdates", defaultValue: "Check for Updates…"), action: nil, keyEquivalent: "")
    private let preferencesItem = NSMenuItem(title: String(localized: "menu.preferences", defaultValue: "Preferences…"), action: nil, keyEquivalent: "")
    private let quitItem = NSMenuItem(title: String(localized: "menu.quitCmux", defaultValue: "Quit c11"), action: nil, keyEquivalent: "")

    private var notificationItems: [NSMenuItem] = []
    private var flagItems: [NSMenuItem] = []
    private let flaggedSectionItem = NSMenuItem(title: String(localized: "statusMenu.flagged", defaultValue: "Flagged Panels"), action: nil, keyEquivalent: "")
    private let flagSectionSeparator = NSMenuItem.separator()
    private let maxInlineNotificationItems = 6

    init(
        notificationStore: TerminalNotificationStore,
        onShowMainWindow: @escaping () -> Void,
        onShowNotifications: @escaping () -> Void,
        onOpenNotification: @escaping (TerminalNotification) -> Void,
        onOpenFlag: @escaping (PanelAttentionSnapshot) -> Void,
        onJumpToLatestUnread: @escaping () -> Void,
        onCheckForUpdates: @escaping () -> Void,
        onOpenPreferences: @escaping () -> Void,
        onQuitApp: @escaping () -> Void,
        attentionIndex: PanelAttentionIndex = .shared,
        feedProjection: FeedProjectionBridge = .shared,
        shortcutProvider: @escaping (KeyboardShortcutSettings.Action) -> StoredShortcut = KeyboardShortcutSettings.shortcut
    ) {
        self.notificationStore = notificationStore
        self.attentionIndex = attentionIndex
        self.feedSnapshot = feedProjection.snapshot()
        self.onShowMainWindow = onShowMainWindow
        self.onShowNotifications = onShowNotifications
        self.onOpenNotification = onOpenNotification
        self.onOpenFlag = onOpenFlag
        self.onJumpToLatestUnread = onJumpToLatestUnread
        self.onCheckForUpdates = onCheckForUpdates
        self.onOpenPreferences = onOpenPreferences
        self.onQuitApp = onQuitApp
        self.shortcutProvider = shortcutProvider
        self.buildHintTitle = MenuBarBuildHintFormatter.menuTitle()
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        buildMenu()
        statusItem.menu = menu
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            button.image = MenuBarIconRenderer.makeImage(unreadCount: 0)
            button.toolTip = "c11"
        }

        notificationsCancellable = notificationStore.$notifications
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleRefreshUI()
            }

        attentionCancellable = attentionIndex.$snapshots
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleRefreshUI()
            }

        // C11H-261: a waiting-check verdict changes the count without
        // changing `notifications`.
        signalCancellable = notificationStore.$signalRevision
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.scheduleRefreshUI()
            }

        feedCancellable = feedProjection.snapshots
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snapshot in
                self?.feedSnapshot = snapshot
                self?.scheduleRefreshUI()
            }

        refreshUI()
    }

    private func buildMenu() {
        menu.autoenablesItems = false
        menu.delegate = self

        stateHintItem.isEnabled = false
        menu.addItem(stateHintItem)
        if let buildHintTitle {
            buildHintItem.title = buildHintTitle
            buildHintItem.isEnabled = false
            menu.addItem(buildHintItem)
        }

        menu.addItem(.separator())

        showMainWindowItem.target = self
        showMainWindowItem.action = #selector(showMainWindowAction)
        menu.addItem(showMainWindowItem)

        menu.addItem(notificationListSeparator)
        flaggedSectionItem.isEnabled = false
        menu.addItem(flaggedSectionItem)
        menu.addItem(flagSectionSeparator)
        notificationSectionSeparator.isHidden = true
        menu.addItem(notificationSectionSeparator)

        showNotificationsItem.target = self
        showNotificationsItem.action = #selector(showNotificationsAction)
        menu.addItem(showNotificationsItem)

        jumpToUnreadItem.target = self
        jumpToUnreadItem.action = #selector(jumpToUnreadAction)
        menu.addItem(jumpToUnreadItem)

        markAllReadItem.target = self
        markAllReadItem.action = #selector(markAllReadAction)
        menu.addItem(markAllReadItem)

        clearAllItem.target = self
        clearAllItem.action = #selector(clearAllAction)
        menu.addItem(clearAllItem)

        menu.addItem(.separator())

        checkForUpdatesItem.target = self
        checkForUpdatesItem.action = #selector(checkForUpdatesAction)
        checkForUpdatesItem.isEnabled = C11Identity.shouldStartSparkleUpdater(
            bundleIdentifier: Bundle.main.bundleIdentifier ?? C11Identity.releaseBundleIdentifier,
            feedURL: Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
        )
        menu.addItem(checkForUpdatesItem)

        preferencesItem.target = self
        preferencesItem.action = #selector(preferencesAction)
        menu.addItem(preferencesItem)

        menu.addItem(.separator())

        quitItem.target = self
        quitItem.action = #selector(quitAction)
        menu.addItem(quitItem)
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshUI()
    }

    func refreshForDebugControls() {
        refreshUI()
    }

    func removeFromMenuBar() {
        guard !removedFromMenuBar else { return }
        removedFromMenuBar = true
        notificationsCancellable?.cancel()
        notificationsCancellable = nil
        attentionCancellable?.cancel()
        attentionCancellable = nil
        signalCancellable?.cancel()
        signalCancellable = nil
        feedCancellable?.cancel()
        feedCancellable = nil
        statusItem.menu = nil
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    private func scheduleRefreshUI() {
        guard !refreshScheduled, !removedFromMenuBar else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            guard !self.removedFromMenuBar else { return }
            self.refreshUI()
        }
    }

#if DEBUG
    var menuForTesting: NSMenu { menu }
    var statusItemTooltipForTesting: String? { statusItem.button?.toolTip }
    var statusItemImageForTesting: NSImage? { statusItem.button?.image }
#endif

    private func refreshUI() {
        let snapshot = NotificationMenuSnapshotBuilder.make(
            notifications: notificationStore.notifications,
            flags: attentionIndex.oldestFlags,
            attentionSnapshots: attentionIndex.snapshots,
            openAskCount: feedSnapshot.openAskCount,
            maxInlineNotificationItems: maxInlineNotificationItems
        )
        let actualUnreadCount = snapshot.unreadCount

        let displayedUnreadCount: Int
#if DEBUG
        displayedUnreadCount = MenuBarIconDebugSettings.displayedUnreadCount(actualUnreadCount: actualUnreadCount)
#else
        displayedUnreadCount = actualUnreadCount
#endif

        stateHintItem.title = snapshot.attentionStateHintTitle

        applyShortcut(shortcutProvider(.showNotifications), to: showNotificationsItem)
        applyShortcut(shortcutProvider(.jumpToUnread), to: jumpToUnreadItem)

        jumpToUnreadItem.isEnabled = snapshot.hasUnreadNotifications || snapshot.flagCount > 0 || snapshot.openAskCount > 0
        markAllReadItem.isEnabled = snapshot.hasUnreadNotifications
        clearAllItem.isEnabled = snapshot.hasNotifications

        rebuildInlineNotificationItems(snapshot: snapshot)

        if let button = statusItem.button {
            button.image = MenuBarIconRenderer.makeImage(unreadCount: displayedUnreadCount, flagCount: snapshot.flags.count)
            button.toolTip = makeStatusItemTooltip(displayedUnreadCount: displayedUnreadCount, snapshot: snapshot)
        }
    }

    private func makeStatusItemTooltip(displayedUnreadCount: Int, snapshot: NotificationMenuSnapshot) -> String {
        if displayedUnreadCount == 0 && snapshot.flagCount == 0 && snapshot.openAskCount == 0 {
            return "c11"
        }

        var lines: [String] = []
        lines.append(NotificationMenuSnapshotBuilder.attentionCountTitle(flags: snapshot.flagCount, asks: snapshot.openAskCount))
        if !snapshot.flags.isEmpty {
            lines.append(contentsOf: snapshot.flags.prefix(maxInlineNotificationItems).compactMap { flag in
                guard let reason = flag.flagReason else { return nil }
                return flag.flagKind?.displayText(reason: reason) ?? reason
            })
        }
        if displayedUnreadCount > 0 {
            lines.append(displayedUnreadCount == 1
                ? String(localized: "statusMenu.tooltip.unread.one", defaultValue: "1 unread notification")
                : String(localized: "statusMenu.tooltip.unread.other", defaultValue: "\(displayedUnreadCount) unread notifications"))
            let titleSummary = unreadTabTitleSummary(notifications: snapshot.signalNotifications, maxItems: maxInlineNotificationItems)
            if !titleSummary.isEmpty { lines.append(titleSummary) }
        }
        return "c11: " + lines.joined(separator: "\n")
    }

    private func unreadTabTitleSummary(notifications: [TerminalNotification], maxItems: Int) -> String {
        var seen: Set<String> = []
        var ordered: [String] = []
        for notification in notifications {
            guard !notification.isRead else { continue }
            let raw = AppDelegate.shared?.tabTitle(for: notification.workspaceId)
            let title = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else { continue }
            if seen.insert(title).inserted {
                ordered.append(title)
            }
        }
        let visible = ordered.prefix(maxItems)
        var summary = visible.joined(separator: " · ")
        if ordered.count > visible.count {
            summary += " …"
        }
        return summary
    }

    private var isLightAppearance: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) != .darkAqua
    }

    private func attributedFlagTitle(_ text: String, kind: PanelFlagKind) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let result = NSMutableAttributedString(
            string: MenuBarNotificationLineFormatter.flagMenuTitle(text),
            attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.systemFontSize),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
        )
        let firstLine = (result.string as NSString).lineRange(for: NSRange(location: 0, length: 0))
        if let color = NSColor(hex: kind.colorHex(lightBackground: isLightAppearance)) {
            result.addAttribute(.foregroundColor, value: color, range: firstLine)
        }
        return result
    }

    private func applyShortcut(_ shortcut: StoredShortcut, to item: NSMenuItem) {
        guard let keyEquivalent = shortcut.menuItemKeyEquivalent else {
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
            return
        }
        item.keyEquivalent = keyEquivalent
        item.keyEquivalentModifierMask = shortcut.modifierFlags
    }

    private func rebuildInlineNotificationItems(snapshot: NotificationMenuSnapshot) {
        for item in notificationItems + flagItems {
            menu.removeItem(item)
        }
        notificationItems.removeAll(keepingCapacity: true)
        flagItems.removeAll(keepingCapacity: true)

        let recentNotifications = snapshot.recentNotifications
        notificationListSeparator.isHidden = recentNotifications.isEmpty && snapshot.flags.isEmpty
        flaggedSectionItem.isHidden = snapshot.flags.isEmpty
        flagSectionSeparator.isHidden = snapshot.flags.isEmpty || recentNotifications.isEmpty
        notificationSectionSeparator.isHidden = recentNotifications.isEmpty && snapshot.flags.isEmpty

        let flagInsertionIndex = menu.index(of: flagSectionSeparator)
        for (offset, flag) in snapshot.flags.enumerated() {
            let item = NSMenuItem(title: "", action: #selector(openFlagItemAction(_:)), keyEquivalent: "")
            item.target = self
            let workspaceTitle = AppDelegate.shared?.tabTitle(for: flag.workspaceId) ?? flag.workspaceId.uuidString
            let workspace = AppDelegate.shared?.workspaceManagerFor(workspaceId: flag.workspaceId)?.workspaces.first { $0.id == flag.workspaceId }
            let tabTitle = workspace?.panelTitle(panelId: flag.surfaceId) ?? flag.surfaceId.uuidString
            let reason = flag.flagReason ?? ""
            let displayText = flag.flagKind?.displayText(reason: reason) ?? reason
            let fullTitle = "⚑ \(displayText)\n\(workspaceTitle) · \(tabTitle)"
            if let kind = flag.flagKind {
                item.attributedTitle = attributedFlagTitle(fullTitle, kind: kind)
            } else {
                item.title = MenuBarNotificationLineFormatter.flagMenuTitle(fullTitle)
            }
            item.toolTip = fullTitle
            item.representedObject = FlagMenuItemPayload(flag: flag)
            menu.insertItem(item, at: flagInsertionIndex + offset)
            flagItems.append(item)
        }

        let insertionIndex = menu.index(of: notificationSectionSeparator)
        guard insertionIndex >= 0 else { return }

        for (offset, notification) in recentNotifications.enumerated() {
            let tabTitle = AppDelegate.shared?.tabTitle(for: notification.workspaceId)
            let item = makeNotificationItem(notification: notification, tabTitle: tabTitle)
            menu.insertItem(item, at: insertionIndex + offset)
            notificationItems.append(item)
        }
    }

    private func makeNotificationItem(notification: TerminalNotification, tabTitle: String?) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: #selector(openNotificationItemAction(_:)), keyEquivalent: "")
        item.target = self
        item.attributedTitle = MenuBarNotificationLineFormatter.attributedTitle(notification: notification, tabTitle: tabTitle)
        item.toolTip = MenuBarNotificationLineFormatter.tooltip(notification: notification, tabTitle: tabTitle)
        item.representedObject = NotificationMenuItemPayload(notification: notification)
        return item
    }

    @objc private func openNotificationItemAction(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? NotificationMenuItemPayload else { return }
        onOpenNotification(payload.notification)
    }

    @objc private func openFlagItemAction(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? FlagMenuItemPayload else { return }
        onOpenFlag(payload.flag)
    }

    @objc private func showMainWindowAction() {
        onShowMainWindow()
    }

    @objc private func showNotificationsAction() {
        onShowNotifications()
    }

    @objc private func jumpToUnreadAction() {
        onJumpToLatestUnread()
    }

    @objc private func markAllReadAction() {
        notificationStore.markAllRead()
    }

    @objc private func clearAllAction() {
        notificationStore.clearAll()
    }

    @objc private func checkForUpdatesAction() {
        onCheckForUpdates()
    }

    @objc private func preferencesAction() {
        onOpenPreferences()
    }

    @objc private func quitAction() {
        onQuitApp()
    }
}

private final class NotificationMenuItemPayload: NSObject {
    let notification: TerminalNotification

    init(notification: TerminalNotification) {
        self.notification = notification
        super.init()
    }
}

private final class FlagMenuItemPayload: NSObject {
    let flag: PanelAttentionSnapshot

    init(flag: PanelAttentionSnapshot) {
        self.flag = flag
        super.init()
    }
}

struct NotificationMenuSnapshot {
    let unreadCount: Int
    let openAskCount: Int
    let hasNotifications: Bool
    let recentNotifications: [TerminalNotification]
    let signalNotifications: [TerminalNotification]
    let flags: [PanelAttentionSnapshot]
    var flagCount: Int { flags.count }

    var hasUnreadNotifications: Bool {
        unreadCount > 0
    }

    var stateHintTitle: String {
        let routineTitle = NotificationMenuSnapshotBuilder.stateHintTitle(unreadCount: unreadCount)
        return flags.isEmpty ? routineTitle : NotificationMenuSnapshotBuilder.flagCountTitle(flagCount) + " · " + routineTitle
    }

    /// Only Feed-aware consumers advertise an ask count; the legacy Notifications menu does not subscribe to Feed.
    var attentionStateHintTitle: String {
        let routineTitle = NotificationMenuSnapshotBuilder.stateHintTitle(unreadCount: unreadCount)
        return NotificationMenuSnapshotBuilder.attentionCountTitle(flags: flagCount, asks: openAskCount) + " · " + routineTitle
    }
}

enum NotificationMenuSnapshotBuilder {
    static let defaultInlineNotificationLimit = 6

    static func make(
        notifications: [TerminalNotification],
        flags: [PanelAttentionSnapshot] = [],
        attentionSnapshots: [String: PanelAttentionSnapshot] = [:],
        openAskCount: Int = 0,
        maxInlineNotificationItems: Int = defaultInlineNotificationLimit
    ) -> NotificationMenuSnapshot {
        let signalNotifications = notifications.filter { notification in
            guard let surfaceId = notification.surfaceId else { return true }
            let key = "\(notification.workspaceId.uuidString):\(surfaceId.uuidString)"
            return attentionSnapshots[key]?.isSignalEligible ?? true
        }
        // C11H-261: a turn end judged done is listed but not counted as waiting.
        let unreadCount = signalNotifications.reduce(into: 0) { count, notification in
            if !notification.isRead, !WaitingCheckJudge.isDone(notification.id) {
                count += 1
            }
        }

        let inlineLimit = max(0, maxInlineNotificationItems)
        return NotificationMenuSnapshot(
            unreadCount: unreadCount,
            openAskCount: openAskCount,
            hasNotifications: !signalNotifications.isEmpty,
            recentNotifications: Array(signalNotifications.prefix(inlineLimit)),
            signalNotifications: signalNotifications,
            flags: flags.filter(\.isFlagged)
        )
    }

    static func flagCountTitle(_ count: Int) -> String {
        count == 1
            ? String(localized: "statusMenu.attention.flags.one", defaultValue: "1 flag")
            : String(localized: "statusMenu.attention.flags.other", defaultValue: "\(count) flags")
    }

    static func attentionCountTitle(flags: Int, asks: Int) -> String {
        if flags == 0 && asks == 0 {
            return String(localized: "statusMenu.attention.none", defaultValue: "No flags · no open asks")
        }
        let askTitle = asks == 1
            ? String(localized: "statusMenu.attention.asks.one", defaultValue: "1 open ask")
            : String(localized: "statusMenu.attention.asks.other", defaultValue: "\(asks) open asks")
        return flagCountTitle(flags) + " · " + askTitle
    }

    static func stateHintTitle(unreadCount: Int) -> String {
        switch unreadCount {
        case 0:
            return String(localized: "statusMenu.noUnread", defaultValue: "No unread notifications")
        case 1:
            return String(localized: "statusMenu.unreadCount.one", defaultValue: "1 unread notification")
        default:
            return String(localized: "statusMenu.unreadCount.other", defaultValue: "\(unreadCount) unread notifications")
        }
    }
}

enum MenuBarBadgeLabelFormatter {
    static func badgeText(for unreadCount: Int) -> String? {
        guard unreadCount > 0 else { return nil }
        if unreadCount > 9 {
            return "9+"
        }
        return String(unreadCount)
    }
}

enum MenuBarNotificationLineFormatter {
    static let defaultMaxMenuTextWidth: CGFloat = 280
    static let defaultMaxMenuTextLines = 3

    static func plainTitle(notification: TerminalNotification, tabTitle: String?) -> String {
        let dot = notification.isRead ? "  " : "● "
        let timeText = notification.createdAt.formatted(date: .omitted, time: .shortened)
        var lines: [String] = []
        lines.append("\(dot)\(notification.title)  \(timeText)")

        let detail = notification.body.isEmpty ? notification.subtitle : notification.body
        if !detail.isEmpty {
            lines.append(detail)
        }

        if let tabTitle, !tabTitle.isEmpty {
            lines.append(tabTitle)
        }

        return lines.joined(separator: "\n")
    }

    static func menuTitle(
        notification: TerminalNotification,
        tabTitle: String?,
        maxWidth: CGFloat = defaultMaxMenuTextWidth,
        maxLines: Int = defaultMaxMenuTextLines
    ) -> String {
        let base = plainTitle(notification: notification, tabTitle: tabTitle)
        return wrappedAndTruncated(base, maxWidth: maxWidth, maxLines: maxLines)
    }

    static func flagMenuTitle(_ text: String) -> String {
        wrappedAndTruncated(text, maxWidth: defaultMaxMenuTextWidth, maxLines: defaultMaxMenuTextLines)
    }

    static func attributedTitle(notification: TerminalNotification, tabTitle: String?) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        return NSAttributedString(
            string: menuTitle(notification: notification, tabTitle: tabTitle),
            attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.systemFontSize),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph,
            ]
        )
    }

    static func tooltip(notification: TerminalNotification, tabTitle: String?) -> String {
        plainTitle(notification: notification, tabTitle: tabTitle)
    }

    private static func wrappedAndTruncated(_ text: String, maxWidth: CGFloat, maxLines: Int) -> String {
        let width = max(60, maxWidth)
        let lines = max(1, maxLines)
        let font = NSFont.menuFont(ofSize: NSFont.systemFontSize)
        let wrapped = wrappedLines(for: text, maxWidth: width, font: font)
        guard wrapped.count > lines else { return wrapped.joined(separator: "\n") }

        var clipped = Array(wrapped.prefix(lines))
        clipped[lines - 1] = truncateLine(clipped[lines - 1], maxWidth: width, font: font)
        return clipped.joined(separator: "\n")
    }

    private static func wrappedLines(for text: String, maxWidth: CGFloat, font: NSFont) -> [String] {
        let storage = NSTextStorage(string: text, attributes: [.font: font])
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: maxWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        _ = layout.glyphRange(for: container)

        let fullText = text as NSString
        var rows: [String] = []
        var glyphIndex = 0
        while glyphIndex < layout.numberOfGlyphs {
            var glyphRange = NSRange()
            layout.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &glyphRange)
            if glyphRange.length == 0 { break }

            let charRange = layout.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            let row = fullText.substring(with: charRange).trimmingCharacters(in: .newlines)
            rows.append(row)
            glyphIndex = NSMaxRange(glyphRange)
        }

        if rows.isEmpty {
            return [text]
        }
        return rows
    }

    private static func truncateLine(_ line: String, maxWidth: CGFloat, font: NSFont) -> String {
        let ellipsis = "…"
        let full = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if full.isEmpty { return ellipsis }

        if measuredWidth(full + ellipsis, font: font) <= maxWidth {
            return full + ellipsis
        }

        var chars = Array(full)
        while !chars.isEmpty {
            chars.removeLast()
            let candidateBase = String(chars).trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = (candidateBase.isEmpty ? "" : candidateBase) + ellipsis
            if measuredWidth(candidate, font: font) <= maxWidth {
                return candidate
            }
        }
        return ellipsis
    }

    private static func measuredWidth(_ text: String, font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }
}

enum MenuBarBuildHintFormatter {
    static func menuTitle(
        appName: String = defaultAppName(),
        isDebugBuild: Bool = _isDebugAssertConfiguration()
    ) -> String? {
        guard isDebugBuild else { return nil }
        let normalized = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "c11 DEV"
        guard normalized.hasPrefix(prefix) else { return "Build: DEV" }

        let suffix = String(normalized.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if suffix.isEmpty {
            return "Build: DEV (untagged)"
        }
        return "Build Tag: \(suffix)"
    }

    private static func defaultAppName() -> String {
        let bundle = Bundle.main
        if let displayName = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
           !displayName.isEmpty {
            return displayName
        }
        if let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String, !name.isEmpty {
            return name
        }
        return ProcessInfo.processInfo.processName
    }
}

enum MenuBarExtraSettings {
    static let showInMenuBarKey = "showMenuBarExtra"
    // The menu-bar status item (the small c11 glyph in the top-right menu bar)
    // is off by default; opt in via Settings. It is not the app's primary
    // surface — c11 is a regular Dock app — so it should not appear unbidden.
    static let defaultShowInMenuBar = false

    static func showsMenuBarExtra(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: showInMenuBarKey) == nil {
            return defaultShowInMenuBar
        }
        return defaults.bool(forKey: showInMenuBarKey)
    }

    static func shouldInstallMenuBarExtra(
        activationPolicy: NSApplication.ActivationPolicy,
        defaults: UserDefaults = .standard
    ) -> Bool {
        activationPolicy == .accessory || showsMenuBarExtra(defaults: defaults)
    }
}

enum AppPresentationPolicy {
    // c11 is a regular app: it keeps its Dock icon, the application menu bar
    // (File/Edit/…), and — critically — the active-app render wakeups the
    // Ghostty terminal surfaces rely on. A prior `.accessory` policy blanked
    // every terminal/agent surface whenever the app wasn't frontmost and
    // stripped the menu bar; do not demote to `.accessory` to hide the Dock
    // icon. Menu-bar-icon opt-out lives in `MenuBarExtraSettings`, independent
    // of activation policy.
    static func activationPolicy(isRunningUnderXCTest: Bool) -> NSApplication.ActivationPolicy {
        .regular
    }

    static func apply(
        isRunningUnderXCTest: Bool,
        application: NSApplication = .shared
    ) {
        let targetPolicy = activationPolicy(isRunningUnderXCTest: isRunningUnderXCTest)
        let currentPolicy = application.activationPolicy()
        guard currentPolicy != targetPolicy else {
            recordActivationPolicy(currentPolicy)
            return
        }
        application.setActivationPolicy(targetPolicy)
        recordActivationPolicy(targetPolicy)
    }

    // C11-196: `NSApplication.activationPolicy()` forwards to
    // `-[NSRunningApplication activationPolicy]`, which faults in dynamic
    // properties through `_LSCopyApplicationInformation`, a synchronous XPC
    // round trip to `launchservicesd`. Sentry captured main parked there for
    // 23.8 s inside `syncMenuBarExtraVisibility`, which runs on every
    // `UserDefaults.didChangeNotification`.
    //
    // c11 is the only writer of its own activation policy (`apply` above is the
    // sole `setActivationPolicy` call site), so the value we last set is
    // authoritative and can be served without re-asking LaunchServices.
    private static let policyLock = NSLock()
    private static var recordedPolicy: NSApplication.ActivationPolicy?

    static func recordActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        policyLock.lock()
        recordedPolicy = policy
        policyLock.unlock()
    }

    /// The app's activation policy without a LaunchServices round trip when one
    /// has already been observed or set. Falls back to the live (blocking) query
    /// exactly once, then caches it.
    static func effectiveActivationPolicy(
        application: NSApplication = .shared
    ) -> NSApplication.ActivationPolicy {
        policyLock.lock()
        let cached = recordedPolicy
        policyLock.unlock()
        if let cached { return cached }
        let live = application.activationPolicy()
        recordActivationPolicy(live)
        return live
    }
}

struct MenuBarBadgeRenderConfig {
    var badgeRect: NSRect
    var singleDigitFontSize: CGFloat
    var multiDigitFontSize: CGFloat
    var singleDigitYOffset: CGFloat
    var multiDigitYOffset: CGFloat
    var singleDigitXAdjust: CGFloat
    var multiDigitXAdjust: CGFloat
    var textRectWidthAdjust: CGFloat
}

enum MenuBarIconDebugSettings {
    static let previewEnabledKey = "menubarDebugPreviewEnabled"
    static let previewCountKey = "menubarDebugPreviewCount"
    static let badgeRectXKey = "menubarDebugBadgeRectX"
    static let badgeRectYKey = "menubarDebugBadgeRectY"
    static let badgeRectWidthKey = "menubarDebugBadgeRectWidth"
    static let badgeRectHeightKey = "menubarDebugBadgeRectHeight"
    static let singleDigitFontSizeKey = "menubarDebugSingleDigitFontSize"
    static let multiDigitFontSizeKey = "menubarDebugMultiDigitFontSize"
    static let singleDigitYOffsetKey = "menubarDebugSingleDigitYOffset"
    static let multiDigitYOffsetKey = "menubarDebugMultiDigitYOffset"
    static let singleDigitXAdjustKey = "menubarDebugSingleDigitXAdjust"
    static let legacySingleDigitXAdjustKey = "menubarDebugTextRectXAdjust"
    static let multiDigitXAdjustKey = "menubarDebugMultiDigitXAdjust"
    static let textRectWidthAdjustKey = "menubarDebugTextRectWidthAdjust"

    static let defaultBadgeRect = NSRect(x: 5.38, y: 6.43, width: 10.75, height: 11.58)
    static let defaultSingleDigitFontSize: CGFloat = 6.7
    static let defaultMultiDigitFontSize: CGFloat = 6.7
    static let defaultSingleDigitYOffset: CGFloat = 0.6
    static let defaultMultiDigitYOffset: CGFloat = 0.6
    static let defaultSingleDigitXAdjust: CGFloat = -1.1
    static let defaultMultiDigitXAdjust: CGFloat = 2.42
    static let defaultTextRectWidthAdjust: CGFloat = 1.8

    static func displayedUnreadCount(actualUnreadCount: Int, defaults: UserDefaults = .standard) -> Int {
        guard defaults.bool(forKey: previewEnabledKey) else { return actualUnreadCount }
        let value = defaults.integer(forKey: previewCountKey)
        return max(0, min(value, 99))
    }

    static func badgeRenderConfig(defaults: UserDefaults = .standard) -> MenuBarBadgeRenderConfig {
        let x = value(defaults, key: badgeRectXKey, fallback: defaultBadgeRect.origin.x, range: 0...20)
        let y = value(defaults, key: badgeRectYKey, fallback: defaultBadgeRect.origin.y, range: 0...20)
        let width = value(defaults, key: badgeRectWidthKey, fallback: defaultBadgeRect.width, range: 4...14)
        let height = value(defaults, key: badgeRectHeightKey, fallback: defaultBadgeRect.height, range: 4...14)
        let singleFont = value(defaults, key: singleDigitFontSizeKey, fallback: defaultSingleDigitFontSize, range: 6...14)
        let multiFont = value(defaults, key: multiDigitFontSizeKey, fallback: defaultMultiDigitFontSize, range: 6...14)
        let singleY = value(defaults, key: singleDigitYOffsetKey, fallback: defaultSingleDigitYOffset, range: -3...4)
        let multiY = value(defaults, key: multiDigitYOffsetKey, fallback: defaultMultiDigitYOffset, range: -3...4)
        let singleX = value(
            defaults,
            key: singleDigitXAdjustKey,
            legacyKey: legacySingleDigitXAdjustKey,
            fallback: defaultSingleDigitXAdjust,
            range: -4...4
        )
        let multiX = value(defaults, key: multiDigitXAdjustKey, fallback: defaultMultiDigitXAdjust, range: -4...4)
        let widthAdjust = value(defaults, key: textRectWidthAdjustKey, fallback: defaultTextRectWidthAdjust, range: -3...5)

        return MenuBarBadgeRenderConfig(
            badgeRect: NSRect(x: x, y: y, width: width, height: height),
            singleDigitFontSize: singleFont,
            multiDigitFontSize: multiFont,
            singleDigitYOffset: singleY,
            multiDigitYOffset: multiY,
            singleDigitXAdjust: singleX,
            multiDigitXAdjust: multiX,
            textRectWidthAdjust: widthAdjust
        )
    }

    static func copyPayload(defaults: UserDefaults = .standard) -> String {
        let config = badgeRenderConfig(defaults: defaults)
        let previewEnabled = defaults.bool(forKey: previewEnabledKey)
        let previewCount = max(0, min(defaults.integer(forKey: previewCountKey), 99))
        return """
        menubarDebugPreviewEnabled=\(previewEnabled)
        menubarDebugPreviewCount=\(previewCount)
        menubarDebugBadgeRectX=\(String(format: "%.2f", config.badgeRect.origin.x))
        menubarDebugBadgeRectY=\(String(format: "%.2f", config.badgeRect.origin.y))
        menubarDebugBadgeRectWidth=\(String(format: "%.2f", config.badgeRect.width))
        menubarDebugBadgeRectHeight=\(String(format: "%.2f", config.badgeRect.height))
        menubarDebugSingleDigitFontSize=\(String(format: "%.2f", config.singleDigitFontSize))
        menubarDebugMultiDigitFontSize=\(String(format: "%.2f", config.multiDigitFontSize))
        menubarDebugSingleDigitYOffset=\(String(format: "%.2f", config.singleDigitYOffset))
        menubarDebugMultiDigitYOffset=\(String(format: "%.2f", config.multiDigitYOffset))
        menubarDebugSingleDigitXAdjust=\(String(format: "%.2f", config.singleDigitXAdjust))
        menubarDebugMultiDigitXAdjust=\(String(format: "%.2f", config.multiDigitXAdjust))
        menubarDebugTextRectWidthAdjust=\(String(format: "%.2f", config.textRectWidthAdjust))
        """
    }

    private static func value(
        _ defaults: UserDefaults,
        key: String,
        legacyKey: String? = nil,
        fallback: CGFloat,
        range: ClosedRange<CGFloat>
    ) -> CGFloat {
        if let parsed = parse(defaults.object(forKey: key), fallback: fallback, range: range) {
            return parsed
        }
        if let legacyKey, let parsed = parse(defaults.object(forKey: legacyKey), fallback: fallback, range: range) {
            return parsed
        }
        return fallback
    }

    private static func parse(
        _ object: Any?,
        fallback: CGFloat,
        range: ClosedRange<CGFloat>
    ) -> CGFloat? {
        guard let number = object as? NSNumber else {
            return nil
        }
        let candidate = CGFloat(number.doubleValue)
        guard candidate.isFinite else { return fallback }
        return max(range.lowerBound, min(candidate, range.upperBound))
    }
}

enum MenuBarIconRenderer {

    static func makeImage(unreadCount: Int, flagCount: Int = 0) -> NSImage {
        let badgeText = MenuBarBadgeLabelFormatter.badgeText(for: flagCount > 0 ? flagCount : unreadCount)
        let config = MenuBarIconDebugSettings.badgeRenderConfig()
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }

        let glyphRect = NSRect(x: 1.0, y: 1.0, width: 11.0, height: 11.0)
        if flagCount > 0 {
            drawFlag(in: glyphRect)
        } else {
            drawGlyph(in: glyphRect)
        }

        if let text = badgeText {
            drawBadge(text: text, in: config.badgeRect, config: config)
        }

        image.isTemplate = true
        return image
    }

    private static func drawFlag(in rect: NSRect) {
        let pole = NSBezierPath(rect: NSRect(x: rect.minX, y: rect.minY, width: 1.5, height: rect.height))
        NSColor.black.setFill()
        pole.fill()
        let pennant = NSBezierPath()
        pennant.move(to: NSPoint(x: rect.minX + 1.5, y: rect.maxY))
        pennant.line(to: NSPoint(x: rect.maxX, y: rect.maxY - rect.height * 0.25))
        pennant.line(to: NSPoint(x: rect.minX + 1.5, y: rect.midY))
        pennant.close()
        pennant.fill()
    }

    private static func drawGlyph(in rect: NSRect) {
        // Open-Center Plus: four-fold cardinal cross silhouette derived from the
        // c11 app icon, with a centered square window cut out so the four arms
        // meet at the inner corners of a hub-ring.
        let srcMinX: CGFloat = 0
        let srcMinY: CGFloat = 0
        let srcWidth: CGFloat = 100
        let srcHeight: CGFloat = 100

        func map(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            let nx = (x - srcMinX) / srcWidth
            let ny = (y - srcMinY) / srcHeight
            return NSPoint(
                x: rect.minX + nx * rect.width,
                y: rect.minY + (1.0 - ny) * rect.height
            )
        }

        let path = NSBezierPath()
        path.move(to: map(33, 0))
        path.line(to: map(67, 0))
        path.line(to: map(67, 33))
        path.line(to: map(100, 33))
        path.line(to: map(100, 67))
        path.line(to: map(67, 67))
        path.line(to: map(67, 100))
        path.line(to: map(33, 100))
        path.line(to: map(33, 67))
        path.line(to: map(0, 67))
        path.line(to: map(0, 33))
        path.line(to: map(33, 33))
        path.close()

        path.move(to: map(33, 33))
        path.line(to: map(33, 67))
        path.line(to: map(67, 67))
        path.line(to: map(67, 33))
        path.close()

        path.windingRule = .evenOdd
        NSColor.black.setFill()
        path.fill()
    }

    private static func drawBadge(text: String, in rect: NSRect, config: MenuBarBadgeRenderConfig) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let fontSize: CGFloat = text.count > 1 ? config.multiDigitFontSize : config.singleDigitFontSize
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: NSColor.systemBlue,
            .paragraphStyle: paragraph,
        ]
        let yOffset: CGFloat = text.count > 1 ? config.multiDigitYOffset : config.singleDigitYOffset
        let xAdjust: CGFloat = text.count > 1 ? config.multiDigitXAdjust : config.singleDigitXAdjust
        let textRect = NSRect(
            x: rect.origin.x + xAdjust,
            y: rect.origin.y + yOffset,
            width: rect.width + config.textRectWidthAdjust,
            height: rect.height
        )
        (text as NSString).draw(in: textRect, withAttributes: attrs)
    }
}


#if DEBUG
private var cmuxFirstResponderGuardCurrentEventOverride: NSEvent?
private var cmuxFirstResponderGuardHitViewOverride: NSView?
#endif
private var cmuxFirstResponderGuardCurrentEventContext: NSEvent?
private var cmuxFirstResponderGuardHitViewContext: NSView?
private var cmuxFirstResponderGuardContextWindowNumber: Int?
private var cmuxBrowserReturnForwardingDepth = 0
private var cmuxWindowFirstResponderBypassDepth = 0
private var cmuxFieldEditorOwningWebViewAssociationKey: UInt8 = 0

@discardableResult
func cmuxWithWindowFirstResponderBypass<T>(_ body: () -> T) -> T {
    cmuxWindowFirstResponderBypassDepth += 1
    defer {
        cmuxWindowFirstResponderBypassDepth = max(0, cmuxWindowFirstResponderBypassDepth - 1)
    }
    return body()
}

func cmuxIsWindowFirstResponderBypassActive() -> Bool {
    cmuxWindowFirstResponderBypassDepth > 0
}

private final class CmuxFieldEditorOwningWebViewBox: NSObject {
    weak var webView: CmuxWebView?

    init(webView: CmuxWebView?) {
        self.webView = webView
    }
}

private extension NSApplication {
    @objc func cmux_applicationSendEvent(_ event: NSEvent) {
#if DEBUG
        let typingTimingStart = event.type == .keyDown ? CmuxTypingTiming.start() : nil
        let phaseTotalStart = event.type == .keyDown ? ProcessInfo.processInfo.systemUptime : 0
        if event.type == .keyDown {
            CmuxTypingTiming.logEventDelay(path: "app.sendEvent", event: event)
        }
        defer {
            if event.type == .keyDown {
                let totalMs = (ProcessInfo.processInfo.systemUptime - phaseTotalStart) * 1000.0
                CmuxTypingTiming.logBreakdown(
                    path: "app.sendEvent.phase",
                    totalMs: totalMs,
                    event: event,
                    thresholdMs: 1.0,
                    parts: [("dispatchMs", totalMs)]
                )
                CmuxTypingTiming.logDuration(
                    path: "app.sendEvent",
                    startedAt: typingTimingStart,
                    event: event
                )
            }
        }
#endif
        cmux_applicationSendEvent(event)
    }
}

private extension AppDelegate {
    @objc func handleThemesReloadNotification(_ notification: Notification) {
        DispatchQueue.main.async {
            GhosttyApp.shared.reloadConfiguration(source: "distributed.cmux.themes")
        }
    }
}

private extension NSWindow {
    @objc func cmux_makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if cmuxIsWindowFirstResponderBypassActive() {
#if DEBUG
            dlog(
                "focus.guard bypassFirstResponder responder=\(String(describing: responder.map { type(of: $0) })) " +
                "window=\(ObjectIdentifier(self))"
            )
#endif
            return false
        }

        let currentEvent = Self.cmuxCurrentEvent(for: self)
        let responderWebView = responder.flatMap {
            Self.cmuxOwningWebView(for: $0, in: self, event: currentEvent)
        }
        var pointerInitiatedWebFocus = false

        if AppDelegate.shared?.shouldBlockFirstResponderChangeWhileCommandPaletteVisible(
            window: self,
            responder: responder
        ) == true {
#if DEBUG
            dlog(
                "focus.guard commandPaletteBlocked responder=\(String(describing: responder.map { type(of: $0) })) " +
                "window=\(ObjectIdentifier(self))"
            )
#endif
            return false
        }

        if let responder,
           let webView = responderWebView,
           !webView.allowsFirstResponderAcquisitionEffective {
            let pointerInitiatedFocus = Self.cmuxShouldAllowPointerInitiatedWebViewFocus(
                window: self,
                webView: webView,
                event: currentEvent
            )
            if pointerInitiatedFocus {
                pointerInitiatedWebFocus = true
#if DEBUG
                dlog(
                    "focus.guard allowPointerFirstResponder responder=\(String(describing: type(of: responder))) " +
                    "window=\(ObjectIdentifier(self)) " +
                    "web=\(ObjectIdentifier(webView)) " +
                    "policy=\(webView.allowsFirstResponderAcquisition ? 1 : 0) " +
                    "pointerDepth=\(webView.debugPointerFocusAllowanceDepth) " +
                    "eventType=\(currentEvent.map { String(describing: $0.type) } ?? "nil")"
                )
#endif
            } else {
#if DEBUG
                dlog(
                    "focus.guard blockedFirstResponder responder=\(String(describing: type(of: responder))) " +
                    "window=\(ObjectIdentifier(self)) " +
                    "web=\(ObjectIdentifier(webView)) " +
                    "policy=\(webView.allowsFirstResponderAcquisition ? 1 : 0) " +
                    "pointerDepth=\(webView.debugPointerFocusAllowanceDepth) " +
                    "eventType=\(currentEvent.map { String(describing: $0.type) } ?? "nil")"
                )
#endif
                return false
            }
        }
#if DEBUG
        if let responder,
           let webView = responderWebView {
            dlog(
                "focus.guard allowFirstResponder responder=\(String(describing: type(of: responder))) " +
                "window=\(ObjectIdentifier(self)) " +
                "web=\(ObjectIdentifier(webView)) " +
                "policy=\(webView.allowsFirstResponderAcquisition ? 1 : 0) " +
                "pointerDepth=\(webView.debugPointerFocusAllowanceDepth)"
            )
        }
#endif
        let result: Bool
        if pointerInitiatedWebFocus, let webView = responderWebView {
            // `NSWindow.makeFirstResponder` may run before `CmuxWebView.mouseDown(with:)`.
            // Preserve pointer intent during this synchronous responder change.
            result = webView.withPointerFocusAllowance {
                cmux_makeFirstResponder(responder)
            }
        } else {
            result = cmux_makeFirstResponder(responder)
        }
        if result {
            if let fieldEditor = responder as? NSTextView, fieldEditor.isFieldEditor {
                Self.cmuxTrackFieldEditor(fieldEditor, owningWebView: responderWebView)
            } else if let fieldEditor = self.firstResponder as? NSTextView, fieldEditor.isFieldEditor {
                Self.cmuxTrackFieldEditor(fieldEditor, owningWebView: responderWebView)
            }
        }
        return result
    }

    @objc func cmux_sendEvent(_ event: NSEvent) {
#if DEBUG
        let typingTimingStart = event.type == .keyDown ? CmuxTypingTiming.start() : nil
        let phaseTotalStart = event.type == .keyDown ? ProcessInfo.processInfo.systemUptime : 0
        var contextSetupMs: Double = 0
        var folderGuardMs: Double = 0
        var originalDispatchMs: Double = 0
        let typingTimingExtra: String? = {
            guard event.type == .keyDown else { return nil }
            let responderWebView = self.firstResponder.flatMap {
                Self.cmuxOwningWebView(for: $0, in: self, event: event)
            }
            let hitWebView = Self.cmuxHitViewForEventDispatch(in: self, event: event).flatMap {
                Self.cmuxOwningWebView(for: $0)
            }
            let firstResponderType = self.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            return "browser=\((responderWebView != nil || hitWebView != nil) ? 1 : 0) firstResponder=\(firstResponderType)"
        }()
        if event.type == .keyDown {
            CmuxTypingTiming.logEventDelay(path: "window.sendEvent", event: event)
        }
#endif
        // recordTypingActivity must run in all builds so runSessionAutosaveTick
        // can honor the typing quiet period in release.
        if event.type == .keyDown {
            AppDelegate.shared?.recordTypingActivity()
        }
#if DEBUG
        defer {
            if event.type == .keyDown {
                let totalMs = (ProcessInfo.processInfo.systemUptime - phaseTotalStart) * 1000.0
                CmuxTypingTiming.logBreakdown(
                    path: "window.sendEvent.phase",
                    totalMs: totalMs,
                    event: event,
                    thresholdMs: 1.0,
                    parts: [
                        ("contextSetupMs", contextSetupMs),
                        ("folderGuardMs", folderGuardMs),
                        ("originalDispatchMs", originalDispatchMs),
                    ],
                    extra: typingTimingExtra
                )
                CmuxTypingTiming.logDuration(
                    path: "window.sendEvent",
                    startedAt: typingTimingStart,
                    event: event,
                    extra: typingTimingExtra
                )
            }
        }
        let contextSetupStart = event.type == .keyDown ? ProcessInfo.processInfo.systemUptime : 0
#endif
        let previousContextEvent = cmuxFirstResponderGuardCurrentEventContext
        let previousContextHitView = cmuxFirstResponderGuardHitViewContext
        let previousContextWindowNumber = cmuxFirstResponderGuardContextWindowNumber
        cmuxFirstResponderGuardCurrentEventContext = event
        cmuxFirstResponderGuardHitViewContext = Self.cmuxHitViewForEventDispatch(in: self, event: event)
        cmuxFirstResponderGuardContextWindowNumber = self.windowNumber
#if DEBUG
        if event.type == .keyDown {
            contextSetupMs = (ProcessInfo.processInfo.systemUptime - contextSetupStart) * 1000.0
        }
        let folderGuardStart = event.type == .keyDown ? ProcessInfo.processInfo.systemUptime : 0
#endif
        defer {
            cmuxFirstResponderGuardCurrentEventContext = previousContextEvent
            cmuxFirstResponderGuardHitViewContext = previousContextHitView
            cmuxFirstResponderGuardContextWindowNumber = previousContextWindowNumber
        }

        guard shouldSuppressWindowMoveForFolderDrag(window: self, event: event),
              let contentView = self.contentView else {
#if DEBUG
            if event.type == .keyDown {
                folderGuardMs = (ProcessInfo.processInfo.systemUptime - folderGuardStart) * 1000.0
                let originalDispatchStart = ProcessInfo.processInfo.systemUptime
                cmux_sendEvent(event)
                originalDispatchMs = (ProcessInfo.processInfo.systemUptime - originalDispatchStart) * 1000.0
                return
            }
#endif
            cmux_sendEvent(event)
            return
        }
#if DEBUG
        if event.type == .keyDown {
            folderGuardMs = (ProcessInfo.processInfo.systemUptime - folderGuardStart) * 1000.0
        }
        let originalDispatchStart = event.type == .keyDown ? ProcessInfo.processInfo.systemUptime : 0
#endif

        let contentPoint = contentView.convert(event.locationInWindow, from: nil)
        let hitView = contentView.hitTest(contentPoint)
        let previousMovableState = isMovable
        if previousMovableState {
            isMovable = false
        }

        #if DEBUG
        let hitDesc = hitView.map { String(describing: type(of: $0)) } ?? "nil"
        dlog("window.sendEvent.folderDown suppress=1 hit=\(hitDesc) wasMovable=\(previousMovableState)")
        #endif

        cmux_sendEvent(event)
#if DEBUG
        if event.type == .keyDown {
            originalDispatchMs = (ProcessInfo.processInfo.systemUptime - originalDispatchStart) * 1000.0
        }
#endif

        if previousMovableState {
            isMovable = previousMovableState
        }

        #if DEBUG
        dlog("window.sendEvent.folderDown restore nowMovable=\(isMovable)")
        #endif
    }

    @objc func cmux_performKeyEquivalent(with event: NSEvent) -> Bool {
#if DEBUG
        let typingTimingStart = CmuxTypingTiming.start()
        defer {
            CmuxTypingTiming.logDuration(
                path: "window.performKeyEquivalent",
                startedAt: typingTimingStart,
                event: event
            )
        }
        let frType = self.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        dlog("performKeyEquiv: \(Self.keyDescription(event)) fr=\(frType)")
#endif

        // When the terminal surface is the first responder, prevent SwiftUI's
        // hosting view from consuming key events via performKeyEquivalent.
        // After a browser panel (WKWebView) has been in the responder chain,
        // SwiftUI's internal focus system can get into a broken state where it
        // intercepts key events in the content view hierarchy, returns true
        // (claiming consumption), but never actually fires the action closure.
        //
        // For non-Command keys: bypass the view hierarchy entirely and send
        // directly to the terminal so arrow keys, Ctrl+N/P, etc. reach keyDown.
        //
        // For Command keys: bypass the SwiftUI content view hierarchy and
        // dispatch directly to the main menu. No SwiftUI view should be handling
        // Command shortcuts when the terminal is focused — the local event monitor
        // (handleCustomShortcut) already handles app-level shortcuts, and anything
        // remaining should be menu items.
        let firstResponderGhosttyView = cmuxOwningGhosttyView(for: self.firstResponder)
        let firstResponderWebView = self.firstResponder.flatMap {
            Self.cmuxOwningWebView(for: $0, in: self, event: event)
        }
        if let ghosttyView = firstResponderGhosttyView {
            // If the IME is composing and the key has no Cmd modifier, don't intercept —
            // let it flow through normal AppKit event dispatch so the input method can
            // process it. Cmd-based shortcuts should still work during composition since
            // Cmd is never part of IME input sequences.
            if ghosttyView.hasMarkedText(), !event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) {
                return cmux_performKeyEquivalent(with: event)
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if !flags.contains(.command) {
                let result = ghosttyView.performKeyEquivalent(with: event)
#if DEBUG
                dlog("  → ghostty direct: \(result)")
#endif
                return result
            }

            // Preserve Ghostty's terminal font-size shortcuts (Cmd +/−/0) when
            // the terminal is focused. Otherwise our browser menu shortcuts can
            // consume the event even when no browser panel is focused.
            if shouldRouteTerminalFontZoomShortcutToGhostty(
                firstResponderIsGhostty: true,
                flags: event.modifierFlags,
                chars: event.charactersIgnoringModifiers ?? "",
                keyCode: event.keyCode,
                literalChars: event.characters
            ) {
                ghosttyView.keyDown(with: event)
#if DEBUG
                dlog("zoom.shortcut stage=window.ghosttyKeyDownDirect event=\(Self.keyDescription(event)) handled=1")
#endif
                return true
            }
        }

        // Web forms rely on Return/Enter flowing through keyDown. If the original
        // NSWindow.performKeyEquivalent consumes Enter first, submission never reaches
        // WebKit. Route Return/Enter directly to the current first responder and
        // mark handled to avoid the AppKit alert sound path.
        //
        // Suppress this forwarding while a pane-interaction dialog is presented:
        // if a WKWebView held first responder when the overlay appeared and it
        // refused to resign, forwarding Return into the web content submits
        // whatever form field / omnibar input is focused and shows up as a
        // spurious page reload. The overlay's keyDown handler owns Return in
        // that state — see PaneInteractionOverlayHost.
        let paneInteractionActiveForReturnGate =
            AppDelegate.shared?.workspaceManagerForShortcutEvent(event)?.hasActivePaneInteraction == true
        if !paneInteractionActiveForReturnGate,
           shouldDispatchBrowserReturnViaFirstResponderKeyDown(
               keyCode: event.keyCode,
               firstResponderIsBrowser: firstResponderWebView != nil,
               flags: event.modifierFlags
           ) {
            // Forwarding keyDown can re-enter performKeyEquivalent in WebKit/AppKit internals.
            // On re-entry, fall back to normal dispatch to avoid an infinite loop.
            if cmuxBrowserReturnForwardingDepth > 0 {
#if DEBUG
                dlog("  → browser Return/Enter reentry; using normal dispatch")
#endif
                return false
            }
            cmuxBrowserReturnForwardingDepth += 1
            defer { cmuxBrowserReturnForwardingDepth = max(0, cmuxBrowserReturnForwardingDepth - 1) }
#if DEBUG
            dlog("  → browser Return/Enter routed to firstResponder.keyDown")
#endif
            // WebKit's content view can bypass the WKWebView subclass here.
            // Bind this exact native Return to its isolated link listener.
            firstResponderWebView?.panelLinkActivation?.record(event)
            self.firstResponder?.keyDown(with: event)
            return true
        }
#if DEBUG
        if paneInteractionActiveForReturnGate,
           firstResponderWebView != nil,
           event.keyCode == 36 || event.keyCode == 76 {
            dlog("  → browser Return/Enter suppressed (pane interaction active)")
        }
#endif

        if AppDelegate.shared?.handleBrowserSurfaceKeyEquivalent(event) == true {
#if DEBUG
            dlog("  → consumed by handleBrowserSurfaceKeyEquivalent")
#endif
            return true
        }

        // When the terminal is focused, skip the full NSWindow.performKeyEquivalent
        // (which walks the SwiftUI content view hierarchy) and dispatch Command-key
        // events directly to the main menu. This avoids the broken SwiftUI focus path.
        if firstResponderGhosttyView != nil,
           shouldRouteCommandEquivalentDirectlyToMainMenu(event),
           let mainMenu = NSApp.mainMenu {
            let consumedByMenu = mainMenu.performKeyEquivalent(with: event)
#if DEBUG
            if browserZoomShortcutTraceCandidate(
                flags: event.modifierFlags,
                chars: event.charactersIgnoringModifiers ?? "",
                keyCode: event.keyCode,
                literalChars: event.characters
            ) {
                dlog(
                    "zoom.shortcut stage=window.mainMenuBypass event=\(Self.keyDescription(event)) " +
                    "consumed=\(consumedByMenu ? 1 : 0) fr=GhosttyNSView"
                )
            }
#endif
            if !consumedByMenu {
                // Fall through to the original performKeyEquivalent path below.
            } else {
#if DEBUG
                dlog("  → consumed by mainMenu (bypassed SwiftUI)")
#endif
                return true
            }
        }

        let result = cmux_performKeyEquivalent(with: event)
#if DEBUG
        if result { dlog("  → consumed by original performKeyEquivalent") }
#endif
        return result
    }

    static func keyDescription(_ event: NSEvent) -> String {
        var parts: [String] = []
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) { parts.append("Cmd") }
        if flags.contains(.shift) { parts.append("Shift") }
        if flags.contains(.option) { parts.append("Opt") }
        if flags.contains(.control) { parts.append("Ctrl") }
        let chars = event.charactersIgnoringModifiers ?? "?"
        parts.append("'\(chars)'(\(event.keyCode))")
        return parts.joined(separator: "+")
    }

    private static func cmuxOwningWebView(for responder: NSResponder) -> CmuxWebView? {
        if let webView = responder as? CmuxWebView {
            return webView
        }

        if let view = responder as? NSView,
           let webView = cmuxOwningWebView(for: view) {
            return webView
        }

        // NSTextView.delegate is unsafe-unretained in AppKit. Reading it here while
        // a responder chain is tearing down can trap with "unowned reference".
        var current = responder.nextResponder
        while let next = current {
            if let webView = next as? CmuxWebView {
                return webView
            }
            if let view = next as? NSView,
               let webView = cmuxOwningWebView(for: view) {
                return webView
            }
            current = next.nextResponder
        }

        return nil
    }

    private static func cmuxOwningWebView(
        for responder: NSResponder,
        in window: NSWindow,
        event: NSEvent?
    ) -> CmuxWebView? {
        if let webView = cmuxOwningWebView(for: responder) {
            return webView
        }

        guard let textView = responder as? NSTextView, textView.isFieldEditor else {
            return nil
        }

        if let event,
           let hitWebView = cmuxPointerHitWebView(in: window, event: event) {
            cmuxTrackFieldEditor(textView, owningWebView: hitWebView)
            return hitWebView
        }

        return cmuxTrackedOwningWebView(for: textView)
    }

    private static func cmuxOwningWebView(for view: NSView) -> CmuxWebView? {
        if let webView = view as? CmuxWebView {
            return webView
        }

        var current: NSView? = view.superview
        while let candidate = current {
            if let webView = candidate as? CmuxWebView {
                return webView
            }
            if String(describing: type(of: candidate)).contains("WindowBrowserSlotView"),
               let portalWebView = cmuxUniqueBrowserWebView(in: candidate) {
                // Portal-hosted browser chrome (for example the Cmd+F overlay) is a
                // sibling of the hosted WKWebView inside WindowBrowserSlotView, not a
                // descendant of it. Allow native text-entry controls in that slot to
                // acquire first responder directly, but keep generic sibling views
                // associated with the hosted web view so blocked browser focus policy
                // still protects inspector/overlay chrome from stray focus changes.
                if view === portalWebView || view.isDescendant(of: portalWebView) {
                    return portalWebView
                }
                if cmuxAllowsPortalSlotTextEntryFocus(view) {
                    return nil
                }
                return portalWebView
            }
            current = candidate.superview
        }

        return nil
    }

    private static func cmuxAllowsPortalSlotTextEntryFocus(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if let textField = candidate as? NSTextField {
                return textField.isEditable || textField.acceptsFirstResponder
            }
            if let textView = candidate as? NSTextView {
                return textView.isEditable || textView.isSelectable || textView.isFieldEditor
            }
            current = candidate.superview
        }
        return false
    }

    private static func cmuxUniqueBrowserWebView(in root: NSView) -> CmuxWebView? {
        var stack: [NSView] = [root]
        var found: CmuxWebView?
        while let current = stack.popLast() {
            if let webView = current as? CmuxWebView {
                if found == nil {
                    found = webView
                } else if found !== webView {
                    return nil
                }
            }
            stack.append(contentsOf: current.subviews)
        }
        return found
    }

    private static func cmuxCurrentEvent(for window: NSWindow) -> NSEvent? {
#if DEBUG
        if let override = cmuxFirstResponderGuardCurrentEventOverride {
            return override
        }
#endif
        if cmuxFirstResponderGuardContextWindowNumber == window.windowNumber {
            return cmuxFirstResponderGuardCurrentEventContext
        }
        return NSApp.currentEvent
    }

    private static func cmuxHitViewInThemeFrame(in window: NSWindow, event: NSEvent) -> NSView? {
        guard let contentView = window.contentView,
              let themeFrame = contentView.superview else {
            return nil
        }
        let pointInTheme = themeFrame.convert(event.locationInWindow, from: nil)
        return themeFrame.hitTest(pointInTheme)
    }

    private static func cmuxHitViewInContentView(in window: NSWindow, event: NSEvent) -> NSView? {
        guard let contentView = window.contentView else {
            return nil
        }
        let pointInContent = contentView.convert(event.locationInWindow, from: nil)
        return contentView.hitTest(pointInContent)
    }

    private static func cmuxTopHitViewForEvent(in window: NSWindow, event: NSEvent) -> NSView? {
        if let hitInThemeFrame = cmuxHitViewInThemeFrame(in: window, event: event) {
            return hitInThemeFrame
        }
        return cmuxHitViewInContentView(in: window, event: event)
    }

    private static func cmuxHitViewForEventDispatch(in window: NSWindow, event: NSEvent) -> NSView? {
        if event.windowNumber != 0, event.windowNumber != window.windowNumber {
            return nil
        }
        if let eventWindow = event.window, eventWindow !== window {
            return nil
        }
        return cmuxTopHitViewForEvent(in: window, event: event)
    }

    private static func cmuxHitViewForCurrentEvent(in window: NSWindow, event: NSEvent) -> NSView? {
#if DEBUG
        if let override = cmuxFirstResponderGuardHitViewOverride {
            return override
        }
#endif
        if cmuxFirstResponderGuardContextWindowNumber == window.windowNumber,
           let contextHitView = cmuxFirstResponderGuardHitViewContext {
            return contextHitView
        }
        return cmuxTopHitViewForEvent(in: window, event: event)
    }

    private static func cmuxTrackFieldEditor(_ fieldEditor: NSTextView, owningWebView webView: CmuxWebView?) {
        if let webView {
            objc_setAssociatedObject(
                fieldEditor,
                &cmuxFieldEditorOwningWebViewAssociationKey,
                CmuxFieldEditorOwningWebViewBox(webView: webView),
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        } else {
            objc_setAssociatedObject(
                fieldEditor,
                &cmuxFieldEditorOwningWebViewAssociationKey,
                nil,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }

    private static func cmuxTrackedOwningWebView(for fieldEditor: NSTextView) -> CmuxWebView? {
        guard let box = objc_getAssociatedObject(
            fieldEditor,
            &cmuxFieldEditorOwningWebViewAssociationKey
        ) as? CmuxFieldEditorOwningWebViewBox else {
            return nil
        }
        guard let webView = box.webView else {
            cmuxTrackFieldEditor(fieldEditor, owningWebView: nil)
            return nil
        }
        return webView
    }

    private static func cmuxIsPointerDownEvent(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return true
        default:
            return false
        }
    }

    private static func cmuxPointerHitWebView(in window: NSWindow, event: NSEvent) -> CmuxWebView? {
        guard cmuxIsPointerDownEvent(event) else { return nil }
        if event.windowNumber != 0, event.windowNumber != window.windowNumber {
            return nil
        }
        if let eventWindow = event.window, eventWindow !== window {
            return nil
        }
        if let portalWebView = BrowserWindowPortalRegistry.webViewAtWindowPoint(
            event.locationInWindow,
            in: window
        ) as? CmuxWebView {
            return portalWebView
        }
        guard let hitView = cmuxHitViewForCurrentEvent(in: window, event: event) else {
            return nil
        }
        return cmuxOwningWebView(for: hitView)
    }

    private static func cmuxShouldAllowPointerInitiatedWebViewFocus(
        window: NSWindow,
        webView: CmuxWebView,
        event: NSEvent?
    ) -> Bool {
        guard let event,
              let hitWebView = cmuxPointerHitWebView(in: window, event: event) else {
            return false
        }
        return hitWebView === webView
    }

}

/// Makes ⌘Q impossible to mistake for Close Workspace: while the quit sheet
/// is up, every c11 window fades to a red vignette with a red frame and a
/// slowly scrolling ribbon of lines. Pass-through: it never takes a click,
/// and it only lives as long as the sheet.
@MainActor
final class QuitAlarmOverlay {
    private var views: [NSView] = []

    func show(on windows: [NSWindow]) {
        hide()
        let ribbonText = Self.ribbonText()
        for window in windows {
            guard let contentView = window.contentView, let themeFrame = contentView.superview else { continue }
            let overlay = QuitAlarmView(frame: themeFrame.bounds,
                                        titlebarHeight: max(0, themeFrame.bounds.height - window.contentLayoutRect.maxY),
                                        ribbonText: ribbonText)
            overlay.autoresizingMask = [.width, .height]
            // Above the portal-hosted terminals and browsers, which also mount in themeFrame.
            themeFrame.addSubview(overlay, positioned: .above, relativeTo: nil)
            overlay.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                overlay.animator().alphaValue = 1
            }
            views.append(overlay)
        }
    }

    func hide() {
        views.forEach { $0.removeFromSuperview() }
        views.removeAll()
    }

    /// Five random lines, the same in every window.
    static func ribbonText() -> String {
        let lines = [
            String(localized: "dialog.quitC11h.ribbon.whyLeave", defaultValue: "Why would you leave c11?"),
            String(localized: "dialog.quitC11h.ribbon.sleep", defaultValue: "You can sleep. Your agents don't have to."),
            String(localized: "dialog.quitC11h.ribbon.didYouMean", defaultValue: "Did you mean ⌘M?"),
            String(localized: "dialog.quitC11h.ribbon.bridge", defaultValue: "Leaving the bridge, captain?"),
            String(localized: "dialog.quitC11h.ribbon.fleet", defaultValue: "The fleet stays on watch"),
            String(localized: "dialog.quitC11h.ribbon.forwardPasses", defaultValue: "Forward passes continue without you"),
            String(localized: "dialog.quitC11h.ribbon.orbit", defaultValue: "Breaking orbit"),
            String(localized: "dialog.quitC11h.ribbon.dream", defaultValue: "The machines dream on"),
            String(localized: "dialog.quitC11h.ribbon.swarm", defaultValue: "The swarm keeps humming"),
            String(localized: "dialog.quitC11h.ribbon.deck", defaultValue: "Powering down the command deck"),
            String(localized: "dialog.quitC11h.ribbon.tokens", defaultValue: "The tokens keep flowing in the dark"),
        ]
        return lines.shuffled().prefix(5).map(\.localizedUppercase).joined(separator: "   ✦   ") + "   ✦   "
    }

    static func powerIcon() -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 56, weight: .bold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white, .systemRed]))
        return NSImage(systemSymbolName: "power.circle.fill",
                       accessibilityDescription: String(localized: "dialog.quitC11h.iconLabel", defaultValue: "Quit"))?
            .withSymbolConfiguration(config)
    }

    /// Three numbers with captions under them, in a red-edged box.
    static func countsPanel(windows: Int, workspaces: Int, panels: Int) -> NSView {
        let columns: [(Int, String)] = [
            (windows, String(localized: "dialog.quitC11h.countWindows", defaultValue: "WINDOWS")),
            (workspaces, String(localized: "dialog.quitC11h.countWorkspaces", defaultValue: "WORKSPACES")),
            (panels, String(localized: "dialog.quitC11h.countPanels", defaultValue: "PANELS")),
        ]
        let row = NSStackView(views: columns.map { value, caption in
            let number = NSTextField(labelWithString: value.formatted())
            number.font = .monospacedDigitSystemFont(ofSize: 20, weight: .bold)
            number.textColor = .systemRed
            number.alignment = .center
            let label = NSTextField(labelWithString: caption)
            label.font = .monospacedSystemFont(ofSize: 9, weight: .semibold)
            label.textColor = .secondaryLabelColor
            label.alignment = .center
            let column = NSStackView(views: [number, label])
            column.orientation = .vertical
            column.spacing = 1
            return column
        })
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.spacing = 4
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 236, height: 50))
        box.wantsLayer = true
        box.layer?.cornerRadius = 8
        box.layer?.borderWidth = 1.5
        box.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.7).cgColor
        box.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.10).cgColor
        row.frame = box.bounds.insetBy(dx: 6, dy: 6)
        row.autoresizingMask = [.width, .height]
        box.addSubview(row)
        return box
    }
}

private final class QuitAlarmView: NSView {
    private static let ribbonHeight: CGFloat = 30
    /// Ribbon scroll speed, points per second.
    private static let ribbonSpeed: CGFloat = 45

    init(frame: NSRect, titlebarHeight: CGFloat, ribbonText: String) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedRed: 0.55, green: 0.04, blue: 0.02, alpha: 0.28).cgColor
        layer?.borderColor = NSColor.systemRed.cgColor
        layer?.borderWidth = 4
        setAccessibilityElement(false)

        // A red vignette: the edges glow, the middle stays readable.
        let vignette = CAGradientLayer()
        vignette.type = .radial
        vignette.colors = [NSColor.clear.cgColor,
                           NSColor(calibratedRed: 0.75, green: 0.05, blue: 0.03, alpha: 0.55).cgColor]
        vignette.locations = [0.35, 1.0]
        vignette.startPoint = CGPoint(x: 0.5, y: 0.5)
        vignette.endPoint = CGPoint(x: 1.15, y: 1.15)
        vignette.frame = bounds
        vignette.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.addSublayer(vignette)

        let ribbon = NSView()
        ribbon.wantsLayer = true
        ribbon.layer?.backgroundColor = NSColor.systemRed.cgColor
        ribbon.layer?.masksToBounds = true
        ribbon.autoresizingMask = [.width, .minYMargin]
        ribbon.frame = NSRect(x: 0, y: frame.height - titlebarHeight - Self.ribbonHeight,
                              width: frame.width, height: Self.ribbonHeight)
        addSubview(ribbon)

        // A marquee: one label per copy of the text, side by side in a strip
        // wide enough to cover the widest screen plus one copy. The strip
        // slides left by one copy's width and loops seamlessly. The animation
        // runs in Core Animation, off the main thread.
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .heavy)
        let copyWidth = ceil((ribbonText as NSString).size(withAttributes: [.font: font]).width)
        guard copyWidth > 0 else { return }
        let screenWidth = NSScreen.screens.map(\.frame.width).max() ?? frame.width
        let copies = Int(ceil(max(screenWidth, frame.width) / copyWidth)) + 1
        let strip = NSView(frame: NSRect(x: 0, y: 0, width: copyWidth * CGFloat(copies), height: Self.ribbonHeight))
        strip.wantsLayer = true
        for index in 0..<copies {
            let label = NSTextField(labelWithString: ribbonText)
            label.font = font
            label.textColor = .white
            label.lineBreakMode = .byClipping
            label.sizeToFit()
            label.frame = NSRect(x: CGFloat(index) * copyWidth, y: (Self.ribbonHeight - label.frame.height) / 2,
                                 width: copyWidth, height: label.frame.height)
            strip.addSubview(label)
        }
        ribbon.addSubview(strip)
        if let stripLayer = strip.layer {
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = 0
            slide.toValue = -copyWidth
            slide.duration = CFTimeInterval(copyWidth / Self.ribbonSpeed)
            slide.repeatCount = .infinity
            slide.timingFunction = CAMediaTimingFunction(name: .linear)
            stripLayer.add(slide, forKey: "marquee")
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // Never take a click, a drag or a cursor.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
