import XCTest
import Darwin
import AppKit

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

@MainActor
final class SocketStartupReadinessTests: XCTestCase {
    private func request(_ method: String) -> String {
        "{\"id\":297,\"method\":\"\(method)\",\"params\":{\"tab_id\":\"tab:1\"}}"
    }

    private func assertNotReady(_ response: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any], file: file, line: line)
        XCTAssertEqual(object["id"] as? Int, 297, file: file, line: line)
        XCTAssertEqual(object["ok"] as? Bool, false, file: file, line: line)
        XCTAssertEqual((object["error"] as? [String: Any])?["code"] as? String, "not_ready", file: file, line: line)
    }

    func testPendingRestoreRejectsGraphAndWorkerCommandsBeforeTargetResolution() throws {
        let controller = TerminalController.makeForTesting()
        controller.setInitialSessionRestoreReady(false)
        // Worker sends, browser evaluation and async telemetry must not bypass
        // the same startup boundary as the main-actor tree/close handlers.
        for method in ["system.tree", "system.identify", "workspace.close", "tab.send_text", "surface.send_text", "browser.eval", "tab.set_metadata", "agent.launch"] {
            try assertNotReady(controller.processCommandUsingSocketExecutionPolicy(request(method)))
        }
        try assertNotReady(controller.processV2Command(request("system.tree")))
        if case .err(.err(let code, _, _)) = controller.resolveSurfaceSendTargets(params: [:]) {
            XCTAssertEqual(code, "not_ready")
        } else { XCTFail("Direct target resolution must reject an incomplete graph") }
    }

    func testPingStaysAvailableAndV1MutationIsNotAcknowledgedDuringRestore() {
        let controller = TerminalController.makeForTesting()
        controller.setInitialSessionRestoreReady(false)
        XCTAssertEqual(controller.processCommandUsingSocketExecutionPolicy("ping"), "PONG")
        XCTAssertTrue(controller.processCommandUsingSocketExecutionPolicy("report_pwd /tmp --tab=tab:1").hasPrefix("ERROR: not_ready:"))
        XCTAssertTrue(controller.processCommand("close_workspace").hasPrefix("ERROR: not_ready:"))
        for method in ["system.ping", "system.capabilities", "system.brand", "auth.login"] {
            XCTAssertNil(controller.startupNotReadyResponse(for: request(method)))
        }
        let ping = controller.processV2Command(request("system.ping"))
        XCTAssertTrue(ping.contains("\"pong\":true"))
    }

    func testPendingRestoreRetainsOnlyExplicitValidBundledReports() {
        let controller = TerminalController.makeForTesting()
        controller.setInitialSessionRestoreReady(false)
        let panel = UUID().uuidString
        let scope = "--tab=\(panel) --panel=\(panel)"
        for command in ["report_tty ttys297 \(scope)", "report_shell_state prompt \(scope)",
                        "report_shell_state running \(scope)", "report_tty ttys298 \(scope)"] {
            XCTAssertEqual(controller.processCommandUsingSocketExecutionPolicy(command), "OK")
        }
        XCTAssertEqual(controller.debugDeferredStartupReportCount, 2, "Coalesce each report kind by tab")
        for command in ["report_tty ttys297", "report_shell_state prompt --tab=tab:1",
                        "report_shell_state invalid \(scope)", "report_tty --tab=\(panel) --panel=\(panel)"] {
            XCTAssertTrue(controller.processCommandUsingSocketExecutionPolicy(command).hasPrefix("ERROR: not_ready:"))
        }
        controller.setInitialSessionRestoreReady(true)
        XCTAssertEqual(controller.debugDeferredStartupReportCount, 0, "Unknown/closed targets must also drain")
    }

    func testCompletedRestoreReleasesStartupRejectionWithoutAListenerSideEffect() {
        let controller = TerminalController.makeForTesting()
        controller.setInitialSessionRestoreReady(false)
        XCTAssertNotNil(controller.startupNotReadyResponse(for: request("system.tree")))
        controller.setInitialSessionRestoreReady(true)
        XCTAssertNil(controller.startupNotReadyResponse(for: request("system.tree")))
        XCTAssertNil(controller.startupNotReadyResponse(for: "report_pwd /tmp"))
        XCTAssertEqual(controller.socketPathSnapshot, "")
        XCTAssertFalse(controller.isListeningForStartupRestore)
    }
}

/// C11-105 regressions. Both checks are host-less and run inside the
/// `c11LogicTests` target so they can guard fast local iteration without
/// touching real sockets or the prod c11's bind file.
@MainActor
final class SocketControlSafetyTests: XCTestCase {

    /// Production bug: a fresh `TerminalController` defaulted `socketPath` to
    /// `SocketControlSettings.stableDefaultSocketPath`. A test whose setUp
    /// called `TerminalController.shared.stop()` would then `unlink()` the
    /// prod c11's bind path while its FD stayed live in-kernel, leaving every
    /// `c11 <cmd>` reporting "Socket not found". The fix initializes the
    /// field to "" and gates `stop()`'s unlink on a non-empty path.
    func testFreshControllerHasEmptySocketPath() {
        let controller = TerminalController.makeForTesting()
        XCTAssertEqual(
            controller.socketPathSnapshot,
            "",
            "A never-started TerminalController must not carry a shared "
            + "default socket path — stop() would unlink it. See C11-105."
        )
    }

    /// Rename hygiene: `.cmuxOnly` was renamed to `.c11Only`. Persisted
    /// `UserDefaults` values from pre-rename builds must still migrate
    /// forward, and the new canonical raw value must parse as well. The
    /// `migrateMode` normalizer is case-insensitive and strips `-`/`_`.
    func testParseAcceptsLegacyAndCanonicalC11OnlyValues() {
        // New canonical raw value (what migrateMode writes back).
        XCTAssertEqual(SocketControlSettings.migrateMode("c11Only"), .c11Only)
        XCTAssertEqual(SocketControlSettings.migrateMode("c11-only"), .c11Only)
        XCTAssertEqual(SocketControlSettings.migrateMode("c11_only"), .c11Only)

        // Legacy raw value persisted by pre-rename builds.
        XCTAssertEqual(SocketControlSettings.migrateMode("cmuxOnly"), .c11Only)
        XCTAssertEqual(SocketControlSettings.migrateMode("cmux-only"), .c11Only)
    }
}

/// Shared "is this a local dev build?" gate used to suppress launch-time
/// auto-dialogs (Agent Skills onboarding, resume picker) for the person
/// rebuilding c11. `isDebugBuild` is injected so the env branch is exercised
/// even though the logic-test target itself compiles DEBUG.
final class SocketControlIsLocalDevBuildTests: XCTestCase {
    func testTaggedReleaseBuildIsDev() {
        XCTAssertTrue(SocketControlSettings.isLocalDevBuild(
            environment: ["CMUX_TAG": "feat-foo"], isDebugBuild: false))
    }

    func testUntaggedReleaseBuildIsNotDev() {
        XCTAssertFalse(SocketControlSettings.isLocalDevBuild(
            environment: [:], isDebugBuild: false))
    }

    func testWhitespaceTagIsNotDev() {
        XCTAssertFalse(SocketControlSettings.isLocalDevBuild(
            environment: ["CMUX_TAG": "   "], isDebugBuild: false))
    }

    func testDebugBuildIsAlwaysDev() {
        XCTAssertTrue(SocketControlSettings.isLocalDevBuild(
            environment: [:], isDebugBuild: true))
    }
}

/// C11H-38: resume is the default and nothing blocks. A launch holds or skips
/// the resume of ended conversations only by an explicit choice (Option held,
/// or "On launch" set in Settings), and `C11_QA_LAUNCH` beats both.
final class LaunchResumeGateTests: XCTestCase {
    private func decide(_ qa: QALaunchPolicy = .off, _ persisted: LaunchResumePolicy = .always,
                        option: Bool = false) -> LaunchResumeDecision {
        LaunchResumePicker.decide(qa: qa, persisted: persisted, optionHeld: option)
    }

    func testResumeIsTheDefault() {
        XCTAssertEqual(decide(), .resume)
        XCTAssertTrue(decide().resumesConversations)
        XCTAssertTrue(decide().restoresSession)
    }

    func testOptionHeldOffersTheChoiceForThisLaunchWhateverTheSetting() {
        XCTAssertEqual(decide(option: true), .ask(.optionHeld))
        XCTAssertEqual(decide(.off, .never, option: true), .ask(.optionHeld))
        XCTAssertFalse(decide(option: true).resumesConversations, "nothing resumes until the operator answers")
        XCTAssertTrue(decide(option: true).restoresSession, "asking never holds back restore or live terminals")
    }

    func testTheSettingsMapToTheThreeWords() {
        XCTAssertEqual(decide(.off, .always), .resume)
        XCTAssertEqual(decide(.off, .ask), .ask(.setting))
        XCTAssertEqual(decide(.off, .never), .startFresh(.setting))
    }

    func testQALaunchBeatsOptionAndTheSetting() {
        XCTAssertEqual(decide(.on(.resume), .never, option: true), .resume)
        XCTAssertEqual(decide(.on(.fresh), .always, option: true), .startFresh(.qaLaunch))
        XCTAssertFalse(decide(.on(.fresh)).restoresSession, "a QA fresh launch restores nothing, as before")
    }

    func testStartFreshAppliesNoSnapshotSoRunningTerminalsGoToRecovered() {
        XCTAssertFalse(decide(.off, .never).restoresSession)
        XCTAssertFalse(decide(.off, .never).resumesConversations, "start fresh never resumes ended conversations")
    }

    func testOptionAndShiftTogetherStartFreshForThisLaunch() {
        let both = LaunchResumePicker.decide(qa: .off, persisted: .always, optionHeld: true, shiftHeld: true)
        XCTAssertEqual(both, .startFresh(.optionShiftHeld))
        XCTAssertEqual(LaunchResumePicker.decide(qa: .off, persisted: .always, optionHeld: false, shiftHeld: true),
                       .resume, "Shift alone does nothing")
        XCTAssertEqual(LaunchResumePicker.decide(qa: .on(.resume), persisted: .never, optionHeld: true, shiftHeld: true),
                       .resume, "QA still wins")
    }

    func testStoredValuesReadAsTheSameThreeWordsAsC11() {
        let suite = "c11h38.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(LaunchResumePolicy.current(defaults: defaults), .always, "unset resumes")
        for stored in ["", "  ", "banana"] {
            defaults.set(stored, forKey: LaunchResumePolicy.defaultsKey)
            XCTAssertEqual(LaunchResumePolicy.current(defaults: defaults), .always, "stored '\(stored)'")
        }
        defaults.set(" Never ", forKey: LaunchResumePolicy.defaultsKey)
        XCTAssertEqual(LaunchResumePolicy.current(defaults: defaults), .never)
        defaults.set("ask", forKey: LaunchResumePolicy.defaultsKey)
        XCTAssertEqual(LaunchResumePolicy.current(defaults: defaults),
                       LaunchResumePolicy.offersAskOption ? .ask : .always)
        XCTAssertEqual(LaunchResumePolicy.defaultsKey, "c11.launch.resumePolicy")
    }
}

/// Parking the resume of ended conversations while the operator chooses.
@MainActor
final class LaunchResumeParkingTests: XCTestCase {
    private func gate(asking: Bool) -> LaunchResumeGate {
        let gate = LaunchResumeGate()
        gate.releaseStagger = 0
        gate.begin(asking: asking)
        return gate
    }

    private func park(_ gate: LaunchResumeGate, _ id: UUID, ran: XCTestExpectation? = nil,
                      _ log: @escaping (UUID) -> Void = { _ in }) -> Bool {
        gate.intercept(panelID: id, workspaceTitle: "W", panelTitle: id.uuidString) {
            log(id); ran?.fulfill()
        }
    }

    func testANonAskingLaunchNeverParksAnything() {
        let gate = gate(asking: false)
        XCTAssertFalse(park(gate, UUID()))
        XCTAssertTrue(gate.held.isEmpty)
    }

    /// The real entry a launch resume takes before it types, with a recording
    /// sink standing in for the typing.
    private func submit(_ gate: LaunchResumeGate, _ id: UUID = UUID(), scoped: Bool = true,
                        record: @escaping () -> Void) async {
        await gate.submit(panelID: id, workspaceTitle: "W", panelTitle: "P", launchScoped: scoped) { record() }
    }

    func testALaunchResumeIsNotTypedWhileAskingAndTypedOnceAfterAnAffirmativeChoice() async {
        let gate = gate(asking: true)
        var typed = 0
        let typedOnce = expectation(description: "typed once")
        await submit(gate) { typed += 1; typedOnce.fulfill() }
        XCTAssertEqual(typed, 0, "nothing is typed before the operator chooses")
        XCTAssertEqual(gate.held.count, 1)
        gate.resumeAll()
        await fulfillment(of: [typedOnce], timeout: 5)
        XCTAssertEqual(typed, 1)
    }

    func testALaunchResumeIsNeverTypedAfterNotNow() async {
        let gate = gate(asking: true)
        var typed = 0
        await submit(gate) { typed += 1 }
        gate.decline()
        await submit(gate) { typed += 1 }
        XCTAssertEqual(typed, 0, "not now drops what was parked and what arrives later")
    }

    func testAManualResumeIsNeverParked() async {
        let gate = gate(asking: true)
        var typed = 0
        await submit(gate, scoped: false) { typed += 1 }
        XCTAssertEqual(typed, 1, "a manual resume runs even while the launch is asking")
        XCTAssertTrue(gate.held.isEmpty)
    }

    func testAStartupRecoveryStaysSubjectToTheAnswerWhateverTheElapsedTime() async {
        let gate = gate(asking: true)
        var typed = 0
        await submit(gate) { typed += 1 }
        XCTAssertEqual(typed, 0, "unanswered: parked, with no timer to let it through")
        XCTAssertEqual(gate.held.count, 1)

        gate.decline()
        // Nothing in the gate reads a clock; a recovery that finishes minutes
        // or hours after the question is still dropped.
        await submit(gate) { typed += 1 }
        XCTAssertEqual(typed, 0, "declined: a late startup recovery is still dropped")
    }

    func testAMarkedTerminalsResolutionIsLaunchScopedUntilItsRecoveryIsSettled() {
        var marks = LaunchRestoreMarks()
        let restored = UUID(), fresh = UUID()
        marks.mark(restored)

        XCTAssertFalse(marks.isStartupResolution(restored, resolved: false), "still unresolved: not its resolution yet")
        XCTAssertTrue(marks.isStartupResolution(restored, resolved: true), "however late the backend answers")
        XCTAssertTrue(marks.isStartupResolution(restored, resolved: true), "reading it spends nothing")
        XCTAssertFalse(marks.isStartupResolution(fresh, resolved: true), "a terminal the launch did not restore")
    }

    func testAPlanReleasedToBeRetriedKeepsItsStartupScope() {
        // The replacement could not attach yet (no launch spec or window), so
        // the plan is released and made again when the panel attaches.
        var marks = LaunchRestoreMarks()
        let id = UUID()
        marks.mark(id)

        marks.consume(id)                                  // planned
        marks.planReleased(id, wasStartup: true)           // could not attach: released
        XCTAssertTrue(marks.isStartupResolution(id, resolved: true), "the retry is still this launch's")

        marks.consume(id)                                  // planned again, and this time it holds
        XCTAssertFalse(marks.isStartupResolution(id, resolved: true),
                       "a genuine end later in the session is ordinary recovery")
    }

    func testAReleasedPlanThatWasNotStartupDoesNotBecomeOne() {
        var marks = LaunchRestoreMarks()
        let id = UUID()
        marks.planReleased(id, wasStartup: false)          // a mid-session end that could not attach yet
        XCTAssertFalse(marks.isStartupResolution(id, resolved: true))
    }

    func testASurvivorsMarkIsSpentSoALaterEndIsNotScoped() {
        var marks = LaunchRestoreMarks()
        let id = UUID()
        marks.mark(id)
        marks.consume(id)       // resolved live: no recovery needed
        XCTAssertFalse(marks.isStartupResolution(id, resolved: true), "its later end is not this launch's")
    }

    func testAnAskingLaunchParksUntilTheOperatorAnswers() {
        let gate = gate(asking: true)
        let a = UUID(), b = UUID()
        XCTAssertTrue(park(gate, a))
        XCTAssertTrue(park(gate, a), "the same panel is held once")
        XCTAssertTrue(park(gate, b))
        XCTAssertEqual(Set(gate.held.map(\.id)), [a, b])
        XCTAssertEqual(gate.held.count, 2)
    }

    func testResumeAllRunsEverythingHeldAndLetsLaterOnesThrough() async {
        let gate = gate(asking: true)
        let ran = expectation(description: "both resumed"); ran.expectedFulfillmentCount = 2
        XCTAssertTrue(park(gate, UUID(), ran: ran))
        XCTAssertTrue(park(gate, UUID(), ran: ran))
        gate.resumeAll()
        await fulfillment(of: [ran], timeout: 5)
        XCTAssertTrue(gate.held.isEmpty)
        XCTAssertEqual(gate.phase, .resumeAll)
        XCTAssertFalse(park(gate, UUID()), "a later arrival after Resume all resumes as it comes")
    }

    func testChoosingResumesOnlyThoseAndLeavesTheRestAndLaterOnesAlone() async {
        let gate = gate(asking: true)
        let keep = UUID(), skip = UUID()
        var resumed: [UUID] = []
        let ran = expectation(description: "chosen resumed")
        XCTAssertTrue(park(gate, keep, ran: ran) { resumed.append($0) })
        XCTAssertTrue(park(gate, skip) { resumed.append($0) })
        gate.resume(only: [keep])
        await fulfillment(of: [ran], timeout: 5)
        XCTAssertEqual(resumed, [keep])
        XCTAssertTrue(park(gate, UUID()), "after choosing, later arrivals are not resumed")
    }

    func testNotNowResumesNothingNowOrLater() {
        let gate = gate(asking: true)
        var resumed = 0
        XCTAssertTrue(park(gate, UUID()) { _ in resumed += 1 })
        gate.decline()
        XCTAssertTrue(gate.held.isEmpty)
        XCTAssertTrue(park(gate, UUID()) { _ in resumed += 1 })
        XCTAssertEqual(resumed, 0)
        XCTAssertEqual(gate.phase, .declined)
    }
}

/// What the banner says, from what the launch did. It reports; it decides nothing.
@MainActor
final class LaunchResumeReportTests: XCTestCase {
    private var now = Date(timeIntervalSince1970: 1_000)

    private func makeReport() -> LaunchResumeReport {
        LaunchResumeReport(clock: { [unowned self] in self.now })
    }

    private func skip(_ why: String = "no transcript") -> LaunchResumeReport.Outcome {
        .skipped(workspaceTitle: "Reviews", panelTitle: "Codex", reason: why)
    }

    func testNothingResumedMeansNoBanner() {
        let report = makeReport()
        XCTAssertNil(report.headline, "before launch decides")
        report.begin(.resume)
        XCTAssertNil(report.headline, "a clean launch with nothing ended says nothing")
    }

    func testCountsEachResumedPanelOnceAndSaysSoInSingularAndPlural() {
        let report = makeReport()
        report.begin(.resume)
        let a = UUID(), b = UUID(), c = UUID()
        report.record(panelID: a, outcome: .resumed)
        XCTAssertEqual(report.headline, "Resumed 1 session.")
        report.record(panelID: a, outcome: .resumed)
        report.record(panelID: b, outcome: .resumed)
        report.record(panelID: c, outcome: .resumed)
        XCTAssertEqual(report.headline, "Resumed 3 sessions.")
    }

    func testSkippedPanelsAreReportedAndNeverCountedAsResumed() {
        let report = makeReport()
        report.begin(.resume)
        report.record(panelID: UUID(), outcome: .resumed)
        report.record(panelID: UUID(), outcome: .resumed)
        let skipped = UUID()
        report.record(panelID: skipped, outcome: skip())
        XCTAssertEqual(report.headline, "Resumed 2 sessions. 1 session was not resumed.")
        XCTAssertEqual(report.skipped.map(\.reason), ["no transcript"])

        report.record(panelID: UUID(), outcome: skip("panel in use"))
        XCTAssertEqual(report.headline, "Resumed 2 sessions. 2 sessions were not resumed.")

        // A later retry that succeeds moves the panel from skipped to resumed.
        report.record(panelID: skipped, outcome: .resumed)
        XCTAssertEqual(report.headline, "Resumed 3 sessions. 1 session was not resumed.")
    }

    /// C11H-99: after an in-place update every agent kept running. None is a
    /// skip, so the banner never says "not resumed" for them.
    func testAgentsThatKeptRunningAreNeverReportedAsNotResumed() {
        let report = makeReport()
        report.begin(.resume)
        let kept = (0..<12).map { _ in UUID() }
        for panel in kept { report.record(panelID: panel, outcome: .kept) }
        XCTAssertEqual(report.headline, "12 agents kept running.")
        XCTAssertEqual(report.keptCount, 12)
        XCTAssertEqual(report.resumedCount, 0)
        XCTAssertTrue(report.skipped.isEmpty, "no Details list of skips")
        XCTAssertFalse(report.headline?.contains("not resumed") ?? true)
    }

    /// A panel skipped before hc said its agent was still running ends as
    /// kept, and the counts stay separate from real resumes and skips.
    func testAKeptAgentReplacesAnEarlierSkipAndCountsApart() {
        let report = makeReport()
        report.begin(.resume)
        let codex = UUID()
        report.record(panelID: codex, outcome: skip("transcript unverified"))
        XCTAssertEqual(report.headline, "1 session was not resumed.")
        report.record(panelID: codex, outcome: .kept)
        XCTAssertEqual(report.headline, "1 agent kept running.")
        XCTAssertTrue(report.skipped.isEmpty)
        report.record(panelID: UUID(), outcome: .resumed)
        report.record(panelID: UUID(), outcome: skip())
        report.record(panelID: UUID(), outcome: .kept)
        XCTAssertEqual(report.headline, "Resumed 1 session. 1 session was not resumed. 2 agents kept running.")
        XCTAssertEqual(LaunchResumeReport.headline(mode: .resumed, resumed: 0, skipped: 0, kept: 0), nil)
    }

    func testOnlySkipsStillReports() {
        let report = makeReport()
        report.begin(.resume)
        report.record(panelID: UUID(), outcome: skip())
        XCTAssertEqual(report.headline, "1 session was not resumed.")
    }

    func testOutcomesAfterTheLaunchWindowAreNotThisLaunchs() {
        let report = makeReport()
        report.begin(.resume)
        now = now.addingTimeInterval(LaunchResumeReport.launchWindow + 1)
        report.record(panelID: UUID(), outcome: .resumed)
        XCTAssertNil(report.headline, "a manual resume an hour later is not part of the launch report")
    }

    /// C11H-99 on an Ask launch: one agent kept running and one session ended.
    /// The keep is recorded once, while the ask strip waits; choosing to
    /// resume (Resume all, or Choose…) counts it with what is resumed.
    func testAnAgentKeptWhileAskingIsCountedOnceTheOperatorChoosesToResume() {
        let report = makeReport()
        report.begin(.ask(.optionHeld))
        let kept = UUID()
        report.record(panelID: kept, outcome: .kept)
        XCTAssertNil(report.headline, "the ask strip owns the line while asking")
        report.startCounting()
        XCTAssertEqual(report.headline, "1 agent kept running.")
        report.record(panelID: UUID(), outcome: .resumed)
        XCTAssertEqual(report.headline, "Resumed 1 session. 1 agent kept running.")
        XCTAssertEqual(report.keptCount, 1)
        XCTAssertTrue(report.skipped.isEmpty)
    }

    /// Only this launch's ask carries: a later launch, or a resume launch that
    /// never asked, starts with nothing kept.
    func testKeptAgentsCarryOnlyFromThisLaunchsAsk() {
        let report = makeReport()
        report.begin(.ask(.optionHeld))
        report.record(panelID: UUID(), outcome: .kept)
        report.begin(.resume)
        XCTAssertEqual(report.keptCount, 0)
        XCTAssertNil(report.headline)
        report.startCounting()
        XCTAssertEqual(report.keptCount, 0, "a second startCounting does not invent kept agents")
    }

    func testAskCountsOnlyAfterTheOperatorChoosesToResume() {
        let report = makeReport()
        report.begin(.ask(.optionHeld))
        report.record(panelID: UUID(), outcome: .resumed)
        XCTAssertNil(report.headline, "the ask banner belongs to the gate")
        report.startCounting()
        report.record(panelID: UUID(), outcome: .resumed)
        XCTAssertEqual(report.headline, "Resumed 1 session.")
        XCTAssertEqual(LaunchResumeReport.askHeadline(count: 1), "1 session ended while c11 was closed.")
        XCTAssertEqual(LaunchResumeReport.askHeadline(count: 4), "4 sessions ended while c11 was closed.")
        XCTAssertNil(LaunchResumeReport.askHeadline(count: 0))
    }

    func testStartFreshCountsTheRunningTerminalsThatWentToRecovered() {
        let report = makeReport()
        report.begin(.startFresh(.setting))
        XCTAssertEqual(report.headline, "Started fresh.")
        let a = UUID()
        report.noteRecovered(panelID: a)
        XCTAssertEqual(report.headline, "Started fresh. 1 running terminal is in the Recovered workspace.")
        report.noteRecovered(panelID: a)
        report.noteRecovered(panelID: UUID())
        report.noteRecovered(panelID: UUID())
        XCTAssertEqual(report.headline, "Started fresh. 3 running terminals are in the Recovered workspace.")
        report.record(panelID: UUID(), outcome: .resumed)
        XCTAssertEqual(report.headline, "Started fresh. 3 running terminals are in the Recovered workspace.",
                       "a start-fresh launch ignores resume outcomes")
    }

    func testStartFreshSaysNothingWithoutASessionToSkipOrATerminalToRecover() {
        let report = makeReport()
        report.begin(.startFresh(.setting), hadPreviousSession: false)
        XCTAssertNil(report.headline, "first launch, nothing recovered")
        report.noteRecovered(panelID: UUID())
        XCTAssertNotNil(report.headline, "a running terminal that went to Recovered is always worth saying")
        report.begin(.startFresh(.qaLaunch))
        report.noteRecovered(panelID: UUID())
        XCTAssertNil(report.headline, "automation is never told")
    }

    func testRecoveredTerminalsAreOnlyCountedOnAStartFreshLaunch() {
        let report = makeReport()
        report.begin(.resume)
        report.noteRecovered(panelID: UUID())
        XCTAssertEqual(report.recoveredCount, 0)
    }

    func testDismissHidesItAndABeginStartsOver() {
        let report = makeReport()
        report.begin(.resume)
        report.record(panelID: UUID(), outcome: .resumed)
        report.dismiss()
        XCTAssertNil(report.headline)
        report.record(panelID: UUID(), outcome: .resumed)
        XCTAssertNil(report.headline, "a dismissed banner stays dismissed")
        report.begin(.resume)
        XCTAssertEqual(report.resumedCount, 0)
        XCTAssertTrue(report.skipped.isEmpty)
    }
}

// MARK: - C11-155: bind-time socket stomp

/// The incident: a staging/debug build launched from a prod c11 pane inherits
/// prod's `CMUX_SOCKET_PATH` and would bind (unlinking) prod's *live* socket.
/// These tests cover the resolution-layer guard (don't adopt a foreign channel's
/// shared default) and the per-bundle namespacing defense-in-depth.
final class SocketCollisionResolutionTests: XCTestCase {

    // c11-2.0:begin-keep (the retired c11h line is the foreign one here)
    func testStagingDoesNotAdoptInheritedProdSocketPath() {
        // A staging bundle launched beside c11h inherits c11h's socket. It must
        // bind staging's own path, never c11h's, even when the path is c11h's
        // Application Support socket.
        let foreign = "/tmp/c11h.sock"
        let path = SocketControlSettings.socketPath(
            environment: ["CMUX_SOCKET_PATH": foreign],
            bundleIdentifier: "com.stage11.c11.staging",
            isDebugBuild: false,
            probeStableDefaultPathEntry: { _ in .missing }
        )
        XCTAssertEqual(path, C11Identity.stagingSocketPath)
        XCTAssertNotEqual(path, foreign)
    }
    // c11-2.0:end-keep

    // c11-2.0:begin-keep (the retired c11h line is the foreign one here)
    func testDebugDoesNotAdoptInheritedStagingSharedSocketPath() {
        let path = SocketControlSettings.socketPath(
            environment: ["CMUX_SOCKET_PATH": "/tmp/c11h-staging.sock"],
            bundleIdentifier: "com.stage11.c11.debug",
            isDebugBuild: false,
            probeStableDefaultPathEntry: { _ in .missing }
        )
        XCTAssertEqual(path, C11Identity.debugSocketPath)
    }
    // c11-2.0:end-keep

    // c11-2.0:begin-keep (the retired c11h line is the foreign one here)
    func testExplicitOptInStillRefusesAForeignPath() {
        let foreign = "/tmp/c11h.sock"
        let refused = SocketControlSettings.socketPath(
            environment: [
                "CMUX_SOCKET_PATH": foreign,
                "CMUX_ALLOW_SOCKET_OVERRIDE": "1",
            ],
            bundleIdentifier: "com.stage11.c11.staging",
            isDebugBuild: false,
            probeStableDefaultPathEntry: { _ in .missing }
        )
        XCTAssertEqual(refused, C11Identity.stagingSocketPath)

        let own = "/tmp/c11-custom.sock"
        let adopted = SocketControlSettings.socketPath(
            environment: [
                "C11_SOCKET_PATH": own,
                "C11_ALLOW_SOCKET_OVERRIDE": "1",
            ],
            bundleIdentifier: "com.stage11.c11.staging",
            isDebugBuild: false,
            probeStableDefaultPathEntry: { _ in .missing }
        )
        XCTAssertEqual(adopted, own)
    }
    // c11-2.0:end-keep

    func testTaggedStagingOverrideStillHonored() {
        let own = "/tmp/c11-staging-my-tag.sock"
        let path = SocketControlSettings.socketPath(
            environment: ["CMUX_SOCKET_PATH": own],
            bundleIdentifier: "com.stage11.c11.staging.my-tag",
            isDebugBuild: false
        )
        XCTAssertEqual(path, own)
    }

    // c11-2.0:begin-keep (the retired c11h line is the foreign one here)
    func testForeignSharedDefaultDetection() {
        XCTAssertFalse(SocketControlSettings.isForeignSharedDefaultSocketPath(
            SocketControlSettings.stableDefaultSocketPath))
        XCTAssertFalse(SocketControlSettings.isForeignSharedDefaultSocketPath("/tmp/c11-debug.sock"))
        XCTAssertFalse(SocketControlSettings.isForeignSharedDefaultSocketPath("/tmp/c11-staging-my-tag.sock"))
        XCTAssertTrue(SocketControlSettings.isForeignSharedDefaultSocketPath("/tmp/c11h-staging.sock"))
        XCTAssertTrue(SocketControlSettings.isForeignSharedDefaultSocketPath("/tmp/c11h-debug.sock"))
        XCTAssertTrue(SocketControlSettings.isForeignSharedDefaultSocketPath("/tmp/c11h-nightly.sock"))
        XCTAssertTrue(SocketControlSettings.isForeignSharedDefaultSocketPath("/tmp/c11h-staging-my-tag.sock"))
        XCTAssertTrue(SocketControlSettings.isForeignSharedDefaultSocketPath("/tmp/c11h-debug-feat-x.sock"))
        XCTAssertTrue(SocketControlSettings.isForeignSharedDefaultSocketPath("/tmp/c11h.sock"))
        XCTAssertTrue(SocketControlSettings.isForeignSharedDefaultSocketPath("/tmp/cmux.sock"))
    }
    // c11-2.0:end-keep

    func testNonProdStableBundleGetsBundleScopedSocket() {
        // A non-prod bundle that still falls through to the stable default (e.g.
        // release-probe) must never resolve to prod's shared path.
        let path = SocketControlSettings.defaultSocketPath(
            bundleIdentifier: "com.stage11.c11.release-probe",
            isDebugBuild: false,
            probeStableDefaultPathEntry: { _ in .missing }
        )
        XCTAssertNotEqual(path, SocketControlSettings.stableDefaultSocketPath)
        XCTAssertEqual(
            path,
            SocketControlSettings.bundleScopedStableSocketPath(
                bundleIdentifier: "com.stage11.c11.release-probe"))
        XCTAssertTrue(path.hasSuffix(".sock"))
    }

    func testProdBundleKeepsCanonicalStableSocket() {
        let path = SocketControlSettings.defaultSocketPath(
            bundleIdentifier: SocketControlSettings.prodBundleIdentifier,
            isDebugBuild: false,
            probeStableDefaultPathEntry: { _ in .missing }
        )
        XCTAssertEqual(path, SocketControlSettings.stableDefaultSocketPath)
    }
}

/// The bind-layer guarantee (C11-155): never unlink a socket a live peer serves.
final class SocketLivenessProbeTests: XCTestCase {

    /// Bind+listen a real unix socket at `path`; caller closes the returned fd.
    private func makeLiveListener(at path: String) -> Int32 {
        Darwin.unlink(path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let sunPathCapacity = MemoryLayout.size(ofValue: addr.sun_path)
        path.withCString { src in
            withUnsafeMutablePointer(to: &addr.sun_path) { dst in
                let dstRaw = UnsafeMutableRawPointer(dst).assumingMemoryBound(to: CChar.self)
                strncpy(dstRaw, src, sunPathCapacity - 1)
            }
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bound, 0, "bind failed errno=\(errno)")
        XCTAssertEqual(Darwin.listen(fd, 4), 0)
        return fd
    }

    func testLiveListenerIsDetected() {
        let path = "/tmp/c11-test-live-\(getpid()).sock"
        let fd = makeLiveListener(at: path)
        defer { Darwin.close(fd); Darwin.unlink(path) }
        XCTAssertTrue(TerminalController.socketHasLiveListener(path: path))
    }

    func testMissingPathIsNotLive() {
        XCTAssertFalse(TerminalController.socketHasLiveListener(
            path: "/tmp/c11-test-absent-\(getpid()).sock"))
    }

    func testRegularFileIsNotLive() {
        let path = "/tmp/c11-test-regular-\(getpid())"
        FileManager.default.createFile(atPath: path, contents: Data("x".utf8))
        defer { Darwin.unlink(path) }
        XCTAssertFalse(TerminalController.socketHasLiveListener(path: path))
    }

    func testStaleSocketFileIsNotLive() {
        // A socket file with no live acceptor (closed listener) is replaceable.
        let path = "/tmp/c11-test-stale-\(getpid()).sock"
        let fd = makeLiveListener(at: path)
        Darwin.close(fd) // file remains on disk, but nobody is accepting
        defer { Darwin.unlink(path) }
        XCTAssertFalse(TerminalController.socketHasLiveListener(path: path))
    }

    func testSafeAlternateForProdPathIsUserScoped() {
        XCTAssertEqual(
            TerminalController.safeAlternateSocketPath(
                afterPeerAliveAt: SocketControlSettings.stableDefaultSocketPath,
                currentUserID: 501),
            SocketControlSettings.userScopedStableSocketPath(currentUserID: 501))
    }

    func testSafeAlternateForOtherPathIsPidStampedSibling() {
        let alt = TerminalController.safeAlternateSocketPath(
            afterPeerAliveAt: "/tmp/c11-staging.sock",
            currentUserID: 501,
            processIdentifier: 4242)
        XCTAssertEqual(alt, "/tmp/c11-staging-4242.sock")
    }
}

/// Pure launch arbitration and executable-identity fixtures; no app, socket,
/// termination, or Launch Services registration is needed by these tests.
final class SingleInstancePolicyTests: XCTestCase {
    private let bundleID = "com.stage11.c11.debug.single-instance-policy"

    private func process(
        _ pid: pid_t,
        bundleIdentifier: String? = "com.stage11.c11.debug.single-instance-policy",
        launchDate: Date? = Date(timeIntervalSince1970: 20),
        terminated: Bool = false,
        finished: Bool = false,
        actual: URL? = URL(fileURLWithPath: "/Applications/c11.app/Contents/MacOS/c11"),
        declared: URL? = URL(fileURLWithPath: "/Applications/c11.app/Contents/MacOS/c11")
    ) -> SingleInstancePolicy.ProcessDescriptor {
        .init(pid: pid, bundleIdentifier: bundleIdentifier, launchDate: launchDate,
              isTerminated: terminated, isFinishedLaunching: finished,
              executableURL: actual, bundleExecutableURL: declared)
    }

    func testOldestRealApplicationWinsRegardlessOfScanOrder() {
        let current = process(300, launchDate: Date(timeIntervalSince1970: 30))
        let oldest = process(200, launchDate: Date(timeIntervalSince1970: 10))
        let intermediate = process(100, launchDate: Date(timeIntervalSince1970: 20))
        for running in [[oldest, intermediate], [intermediate, oldest]] {
            XCTAssertEqual(SingleInstancePolicy.incumbent(current: current, running: running)?.pid, oldest.pid)
        }
        XCTAssertNil(SingleInstancePolicy.incumbent(current: oldest, running: [current, intermediate]))
    }

    func testEqualLaunchDatesChooseOneDeterministicWinner() {
        let lowerPID = process(101)
        let higherPID = process(102)
        XCTAssertNil(SingleInstancePolicy.incumbent(current: lowerPID, running: [higherPID]))
        XCTAssertEqual(SingleInstancePolicy.incumbent(current: higherPID, running: [lowerPID])?.pid, lowerPID.pid)
    }

    func testCurrentPIDTerminatedAppsAndDifferentTagsDoNotConflict() {
        let current = process(100)
        let running = [
            process(100, launchDate: nil, finished: true),
            process(101, terminated: true, finished: true),
            process(102, bundleIdentifier: "com.stage11.c11", finished: true),
            process(103, bundleIdentifier: "com.stage11.c11.debug.other-tag", finished: true)
        ]
        XCTAssertNil(SingleInstancePolicy.incumbent(current: current, running: running))
    }

    func testMissingRequiredIdentityMetadataAndNonFileURLsAreIgnored() {
        let current = process(200)
        let incomplete = [
            process(1, bundleIdentifier: nil),
            process(2, bundleIdentifier: ""),
            process(3, actual: nil),
            process(4, declared: nil),
            process(5, actual: URL(string: "https://example.invalid/c11")),
            process(6, declared: URL(string: "https://example.invalid/c11")),
            process(0), process(-1)
        ]
        for candidate in incomplete {
            XCTAssertFalse(SingleInstancePolicy.isRealMainApplication(candidate, matchingBundleIdentifier: bundleID))
        }
        XCTAssertNil(SingleInstancePolicy.incumbent(current: current, running: incomplete))
    }

    func testHelpersAndEmbeddedCLIAreNeverIncumbents() {
        let current = process(200)
        let helper = process(1, actual: URL(fileURLWithPath: "/Applications/c11.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"))
        let cliURL = URL(fileURLWithPath: "/Applications/c11.app/Contents/Resources/bin/c11")
        let legacyCLIURL = URL(fileURLWithPath: "/Applications/c11.app/Contents/Resources/bin/cmux")
        let candidates = [
            helper,
            process(2, actual: cliURL),
            process(3, actual: cliURL, declared: cliURL),
            process(4, actual: legacyCLIURL, declared: legacyCLIURL)
        ]
        XCTAssertNil(SingleInstancePolicy.incumbent(current: current, running: candidates))
        for candidate in candidates {
            XCTAssertFalse(SingleInstancePolicy.isRealMainApplication(candidate, matchingBundleIdentifier: bundleID))
        }
    }

    func testFinishedIncumbentWinsWhenLaunchDatesAreMissing() {
        let newcomer = process(100, launchDate: nil)
        let established = process(200, launchDate: nil, finished: true)
        XCTAssertEqual(SingleInstancePolicy.incumbent(current: newcomer, running: [established])?.pid, established.pid)
        XCTAssertNil(SingleInstancePolicy.incumbent(current: established, running: [newcomer]))
    }

    func testFinishedIncumbentTakesPrecedenceOverOlderUnfinishedProcess() {
        let olderUnfinished = process(100, launchDate: Date(timeIntervalSince1970: 10))
        let established = process(200, launchDate: Date(timeIntervalSince1970: 20), finished: true)
        XCTAssertEqual(SingleInstancePolicy.incumbent(current: olderUnfinished, running: [established])?.pid, established.pid)
        XCTAssertNil(SingleInstancePolicy.incumbent(current: established, running: [olderUnfinished]))
    }

    func testUnknownLaunchDateIsConservativelyOldestWithinTheSameCompletionState() {
        let unknown = process(200, launchDate: nil)
        let known = process(100, launchDate: Date(timeIntervalSince1970: 10))
        XCTAssertEqual(SingleInstancePolicy.incumbent(current: known, running: [unknown])?.pid, unknown.pid)
        XCTAssertNil(SingleInstancePolicy.incumbent(current: unknown, running: [known]))
    }

    func testTwoUnknownDateContendersCannotBothYield() {
        let first = process(100, launchDate: nil)
        let second = process(101, launchDate: nil)
        XCTAssertNil(SingleInstancePolicy.incumbent(current: first, running: [second]))
        XCTAssertEqual(SingleInstancePolicy.incumbent(current: second, running: [first])?.pid, first.pid)
    }

    func testCopiedAppAndSymlinkedBundleUseTheirOwnDeclaredMainExecutable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("c11-single-instance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try makeBundle(at: root.appendingPathComponent("Original.app"))
        let copied = root.appendingPathComponent("Copied.app")
        try FileManager.default.copyItem(at: original, to: copied)
        let alias = root.appendingPathComponent("Alias.app")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: copied)
        let originalExecutable = try XCTUnwrap(Bundle(url: original)?.executableURL)
        let copiedExecutable = try XCTUnwrap(Bundle(url: copied)?.executableURL)
        let symlinkExecutable = alias.appendingPathComponent("Contents/MacOS/c11")
        let current = process(200, actual: originalExecutable, declared: originalExecutable)
        let copy = process(100, actual: copiedExecutable, declared: copiedExecutable)
        XCTAssertNotEqual(copiedExecutable, originalExecutable)
        XCTAssertEqual(SingleInstancePolicy.incumbent(current: current, running: [copy])?.pid, copy.pid)
        XCTAssertTrue(SingleInstancePolicy.isRealMainApplication(
            process(101, actual: symlinkExecutable, declared: copiedExecutable), matchingBundleIdentifier: bundleID))
        XCTAssertTrue(SingleInstancePolicy.isRealMainApplication(
            process(102, actual: copiedExecutable, declared: symlinkExecutable), matchingBundleIdentifier: bundleID))
        XCTAssertFalse(SingleInstancePolicy.isRealMainApplication(
            process(103, actual: copiedExecutable, declared: originalExecutable), matchingBundleIdentifier: bundleID))
    }

    private func makeBundle(at url: URL) throws -> URL {
        let contents = url.appendingPathComponent("Contents")
        let executable = contents.appendingPathComponent("MacOS/c11")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture executable identity only".utf8).write(to: executable)
        let info: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleExecutable": "c11",
            "CFBundlePackageType": "APPL"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return url
    }
}

/// C11-347: socket password mode through the connection loop `handleClient`
/// runs, over a real socketpair. Each conversation is written in full and the
/// client half-closes before the loop starts, so the loop serves every line and
/// stops at EOF on the test thread: no listener, no second thread, no waiting.
/// Every controller is a fresh one that reads only the password the test gives it.
@MainActor
final class SocketPasswordModeTests: XCTestCase {
    private let authRequired = "ERROR: Authentication required — send auth <password> first"
    private var tempDir: URL!

    /// Counts Keychain reads; only touched on the test thread.
    private final class KeychainStub: @unchecked Sendable {
        let password: String?
        var reads = 0
        init(_ password: String?) { self.password = password }
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        // The lazy Keychain fallback is cached once per process.
        SocketControlPasswordStore.resetLazyKeychainFallbackCacheForTests()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-socket-password-mode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        SocketControlPasswordStore.resetLazyKeychainFallbackCacheForTests()
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try super.tearDownWithError()
    }

    func testUnauthenticatedCommandsAreRejectedAndNeverExecuted() throws {
        let controller = try makeController(filePassword: "hunter2")
        let session = try converse(controller, [
            "ping",
            #"{"id":7,"method":"system.ping","params":{}}"#,
            "new_workspace",
            #"{"id":8,"method":"workspace.create","params":{}}"#,
        ])
        XCTAssertEqual(session.executed, [])
        XCTAssertEqual(session.responses.count, 4)
        XCTAssertEqual(session.responses.first, authRequired)
        try assertV2Error(session.responses[1], id: 7, code: "auth_required")
        XCTAssertEqual(session.responses[2], authRequired)
        try assertV2Error(session.responses[3], id: 8, code: "auth_required")
    }

    func testWrongOrMissingPasswordIsRejectedAndLeavesTheConnectionLocked() throws {
        let controller = try makeController(filePassword: "hunter2")
        let session = try converse(controller, [
            "auth not-the-password",
            "auth HUNTER2",
            "auth",
            "ping",
            #"{"id":3,"method":"auth.login","params":{"password":"hunter"}}"#,
            #"{"id":4,"method":"auth.login","params":{}}"#,
            #"{"id":5,"method":"system.ping","params":{}}"#,
        ])
        XCTAssertEqual(session.executed, [])
        XCTAssertEqual(session.responses.count, 7)
        XCTAssertEqual(Array(session.responses.prefix(4)), [
            "ERROR: Invalid password",
            "ERROR: Invalid password",
            "ERROR: Missing password. Usage: auth <password>",
            authRequired,
        ])
        try assertV2Error(session.responses[4], id: 3, code: "auth_failed")
        try assertV2Error(session.responses[5], id: 4, code: "invalid_params")
        try assertV2Error(session.responses[6], id: 5, code: "auth_required")
    }

    func testCorrectPasswordAuthenticatesTheRestOfTheConnection() throws {
        let controller = try makeController(filePassword: "hunter2")

        let v1 = try converse(controller, ["auth hunter2", "ping"])
        XCTAssertEqual(v1.responses, ["OK: Authenticated", "PONG"])
        XCTAssertEqual(v1.executed, ["ping"])

        let ping = #"{"id":2,"method":"system.ping","params":{}}"#
        let v2 = try converse(controller, [#"{"id":1,"method":"auth.login","params":{"password":"hunter2"}}"#, ping])
        XCTAssertEqual(v2.executed, [ping])
        XCTAssertEqual(v2.responses.count, 2)
        let login = try jsonObject(v2.responses.first ?? "")
        XCTAssertEqual(login["id"] as? Int, 1)
        XCTAssertEqual(login["ok"] as? Bool, true)
        XCTAssertEqual((login["result"] as? [String: Any])?["authenticated"] as? Bool, true)
        let pong = try jsonObject(v2.responses[1])
        XCTAssertEqual(pong["ok"] as? Bool, true, v2.responses[1])
        XCTAssertEqual((pong["result"] as? [String: Any])?["pong"] as? Bool, true, v2.responses[1])
    }

    func testAuthenticationEndsWithItsConnection() throws {
        let controller = try makeController(filePassword: "hunter2")
        XCTAssertEqual(try converse(controller, ["auth hunter2", "ping"]).responses, ["OK: Authenticated", "PONG"])

        let next = try converse(controller, ["ping"])
        XCTAssertEqual(next.responses, [authRequired])
        XCTAssertEqual(next.executed, [])
    }

    func testPasswordModeWithoutAPasswordRejectsEveryLogin() throws {
        let keychain = KeychainStub(nil)
        let controller = try makeController(keychain: keychain)
        let session = try converse(controller, [
            "auth anything",
            #"{"id":6,"method":"auth.login","params":{"password":"anything"}}"#,
            "ping",
        ])
        XCTAssertEqual(session.executed, [])
        XCTAssertEqual(session.responses.count, 3)
        XCTAssertEqual(session.responses.first, "ERROR: Password mode is enabled but no socket password is configured in Settings.")
        try assertV2Error(session.responses[1], id: 6, code: "auth_unconfigured")
        XCTAssertEqual(session.responses[2], authRequired)
        XCTAssertEqual(keychain.reads, 1, "the legacy Keychain item is read once, then cached")
    }

    /// The shipped order: environment, then password file, then legacy Keychain.
    func testExpectedPasswordFollowsTheShippedSourceOrder() throws {
        let unusedKeychain = KeychainStub("keychain-secret")
        let envFirst = try makeController(
            environment: [SocketControlSettings.socketPasswordEnvKey: "env-secret"],
            filePassword: "file-secret",
            keychain: unusedKeychain
        )
        XCTAssertEqual(
            try converse(envFirst, ["auth file-secret", "auth keychain-secret", "auth env-secret"]).responses,
            ["ERROR: Invalid password", "ERROR: Invalid password", "OK: Authenticated"]
        )

        let fileSecond = try makeController(filePassword: "file-secret", keychain: unusedKeychain)
        XCTAssertEqual(
            try converse(fileSecond, ["auth keychain-secret", "auth file-secret"]).responses,
            ["ERROR: Invalid password", "OK: Authenticated"]
        )
        XCTAssertEqual(unusedKeychain.reads, 0, "a configured environment or file never reaches the Keychain")

        let keychain = KeychainStub("keychain-secret")
        let keychainLast = try makeController(keychain: keychain)
        XCTAssertEqual(
            try converse(keychainLast, ["auth file-secret", "auth keychain-secret", "ping"]).responses,
            ["ERROR: Invalid password", "OK: Authenticated", "PONG"]
        )
        XCTAssertEqual(keychain.reads, 1)
    }

    func testSwitchingToPasswordModeLocksAnOpenConnection() throws {
        let controller = try makeController(mode: .automation, filePassword: "hunter2")
        let session = try converse(controller, ["ping", "ping"]) { _ in
            // The operator picks password mode while this connection is open.
            controller.accessMode = .password
        }
        XCTAssertEqual(session.responses, ["PONG", authRequired])
        XCTAssertEqual(session.executed, ["ping"])
    }

    func testUnauthenticatedMarkdownWatchStreamIsRejectedAndEndsTheConnection() throws {
        let controller = try makeController(filePassword: "hunter2")
        let session = try converse(controller, [
            #"{"id":9,"method":"markdown.visible","params":{"watch":true}}"#,
            "auth hunter2",
        ])
        // The stream bypasses `execute`; the auth_required reply is the check.
        XCTAssertEqual(session.responses.count, 1, "a refused stream closes the connection: \(session.responses)")
        try assertV2Error(session.responses.first ?? "", id: 9, code: "auth_required")
    }

    // MARK: - Harness

    private func makeController(
        mode: SocketControlMode = .password,
        environment: [String: String] = [:],
        filePassword: String? = nil,
        keychain: KeychainStub = KeychainStub(nil)
    ) throws -> TerminalController {
        let fileURL = tempDir.appendingPathComponent("socket-control-password-\(UUID().uuidString)", isDirectory: false)
        if let filePassword {
            try SocketControlPasswordStore.savePassword(filePassword, fileURL: fileURL)
        }
        let controller = TerminalController.makeForTesting(socketPasswordSource: .init(
            environment: { environment },
            fileURL: fileURL,
            loadKeychainPassword: {
                keychain.reads += 1
                return keychain.password
            }
        ))
        controller.accessMode = mode
        return controller
    }

    /// One connection: sends `commands`, half-closes, serves to EOF, and returns
    /// each response line plus every command that reached the real executor.
    private func converse(
        _ controller: TerminalController,
        _ commands: [String],
        onExecute: ((String) -> Void)? = nil
    ) throws -> (responses: [String], executed: [String]) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw posixError("socketpair") }
        let client = fds[0]
        let server = fds[1]
        defer { close(client) }

        let request = Array(commands.map { $0 + "\n" }.joined().utf8)
        guard write(client, request, request.count) == request.count, shutdown(client, SHUT_WR) == 0 else {
            close(server)
            throw posixError("write")
        }

        var executed: [String] = []
        controller.serveClientCommandLines(
            socket: server,
            callerTTYDevice: nil,
            shouldContinue: { true },
            execute: { command in
                executed.append(command)
                let response = controller.processCommandUsingSocketExecutionPolicy(command)
                onExecute?(command)
                return response
            }
        )
        close(server)

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(client, &buffer, buffer.count)
            if count < 0 { throw posixError("read") }
            if count == 0 { break }
            output.append(contentsOf: buffer[0..<count])
        }
        var lines = String(decoding: output, as: UTF8.self).components(separatedBy: "\n")
        XCTAssertEqual(lines.last, "", "every response ends with a newline")
        lines.removeLast()
        return (lines, executed)
    }

    private func jsonObject(_ line: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], line)
    }

    private func assertV2Error(_ line: String, id: Int, code: String, file: StaticString = #filePath, line sourceLine: UInt = #line) throws {
        let object = try jsonObject(line)
        XCTAssertEqual(object["id"] as? Int, id, line, file: file, line: sourceLine)
        XCTAssertEqual(object["ok"] as? Bool, false, line, file: file, line: sourceLine)
        XCTAssertEqual((object["error"] as? [String: Any])?["code"] as? String, code, line, file: file, line: sourceLine)
    }

    private func posixError(_ operation: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [
            NSLocalizedDescriptionKey: "\(operation) failed: \(String(cString: strerror(errno)))"
        ])
    }
}

/// C11-724: a socket caller never brings c11 forward or takes the key window,
/// except through `focus_window` and `window.focus`. Settings and the
/// feedback composer open without activating c11, whatever `activate` says,
/// and an explicit window or workspace that names nothing opens nothing.
@MainActor
final class SocketWindowOpenTests: XCTestCase {
    private final class Record {
        var activations = 0
        var settings: [SettingsNavigationTarget?] = []
        var composers = 0
    }

    private var record = Record()
    private var savedActivate: (@MainActor () -> Void)?
    private var savedShowSettings: (@MainActor (SettingsNavigationTarget?) -> Void)?
    private var composerObserver: NSObjectProtocol?

    override func setUp() {
        super.setUp()
        let record = Record()
        self.record = record
        savedActivate = C11AppActivation.activateApp
        savedShowSettings = SocketWindowPresenter.showSettings
        C11AppActivation.activateApp = { [weak record] in record?.activations += 1 }
        SocketWindowPresenter.showSettings = { [weak record] target in record?.settings.append(target) }
        composerObserver = NotificationCenter.default.addObserver(
            forName: .feedbackComposerRequested, object: nil, queue: nil
        ) { [weak record] _ in record?.composers += 1 }
    }

    override func tearDown() {
        if let savedActivate { C11AppActivation.activateApp = savedActivate }
        if let savedShowSettings { SocketWindowPresenter.showSettings = savedShowSettings }
        if let composerObserver { NotificationCenter.default.removeObserver(composerObserver) }
        super.tearDown()
    }

    private func call(_ controller: TerminalController, _ method: String,
                      _ params: [String: Any]) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: ["id": 724, "method": method, "params": params])
        let command = String(decoding: data, as: UTF8.self)
        let response = await Task.detached { controller.processCommandUsingSocketExecutionPolicy(command) }.value
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any])
    }

    /// Lets the handlers' main-queue work run.
    private func settle() async {
        for _ in 0..<10 { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    func testSettingsOpensWithoutActivatingC11WhateverActivateSays() async throws {
        let controller = TerminalController.makeForTesting()
        for params: [String: Any] in [["target": "keyboardShortcuts", "activate": true], [:], ["activate": false]] {
            let response = try await call(controller, "settings.open", params)
            XCTAssertEqual(response["ok"] as? Bool, true, "\(params): \(response)")
        }
        await settle()
        XCTAssertEqual(record.settings, [.keyboardShortcuts, nil, nil], "Settings did not open once per request")
        XCTAssertEqual(record.activations, 0, "a socket request brought c11 forward")
    }

    func testFeedbackComposerOpensWithoutActivatingC11() async throws {
        let controller = TerminalController.makeForTesting()
        let response = try await call(controller, "feedback.open", ["activate": true])
        XCTAssertEqual(response["ok"] as? Bool, true, "\(response)")
        await settle()
        XCTAssertEqual(record.composers, 1, "the composer did not open")
        XCTAssertEqual(record.activations, 0, "a socket request brought c11 forward")
    }

    func testFeedbackOpenRefusesAWindowOrWorkspaceThatNamesNothing() async throws {
        let controller = TerminalController.makeForTesting()
        for key in ["window_id", "workspace_id"] {
            let response = try await call(controller, "feedback.open", [key: UUID().uuidString, "activate": true])
            XCTAssertEqual(response["ok"] as? Bool, false, "\(key): \(response)")
            XCTAssertEqual((response["error"] as? [String: Any])?["code"] as? String, "not_found", "\(key): \(response)")
        }
        await settle()
        XCTAssertEqual(record.composers, 0, "the composer opened in another window for a target that names nothing")
        XCTAssertEqual(record.activations, 0)
    }

    /// A restart asked for while another app is in front relaunches with
    /// `open -g`; one asked for from c11 in front comes back in front.
    func testARestartFromBehindAnotherAppComesBackBehindIt() {
        let behind = AppDelegate.selfRelaunchScript(pid: 4242, bundlePath: "/Applications/c11.app",
                                                    noResume: true, inBackground: true)
        XCTAssertTrue(behind.hasSuffix("/usr/bin/open -n -g '/Applications/c11.app' --args "
                                       + "\(AppDelegate.restartBehindArgument) \(AppDelegate.restartNoResumeArgument)"), behind)
        XCTAssertTrue(behind.hasPrefix("while kill -0 4242 2>/dev/null; do sleep 0.1; done; "), behind)
        let front = AppDelegate.selfRelaunchScript(pid: 4242, bundlePath: "/Applications/c11.app",
                                                   noResume: false, inBackground: false)
        XCTAssertTrue(front.hasSuffix("/usr/bin/open -n '/Applications/c11.app'"), front)
    }

    /// A socket caller reporting an activation (the `app.simulate_active`
    /// test hook) raises no skills window; the operator's own activation and
    /// an explicit window-focus request still may.
    func testASocketReportedActivationRaisesNoSkillsWindow() {
        XCTAssertTrue(AppDelegate.offersSkillsOnboardingOnActivation(underXCTest: false))
        XCTAssertFalse(AppDelegate.offersSkillsOnboardingOnActivation(underXCTest: true))
        for method in ["app.simulate_active", "simulate_app_active"] {
            let context = SocketCommandContext(method: method, allowsFocus: false, callerPanelId: nil)
            SocketCommandContext.withContext(context) {
                XCTAssertFalse(AppDelegate.offersSkillsOnboardingOnActivation(underXCTest: false), method)
            }
        }
        let focus = SocketCommandContext(method: "window.focus", allowsFocus: true, callerPanelId: nil)
        SocketCommandContext.withContext(focus) {
            XCTAssertTrue(AppDelegate.offersSkillsOnboardingOnActivation(underXCTest: false))
        }
    }

    private final class SheetSpy: NSAlert {
        var sheets = 0
        override func beginSheetModal(for sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
            sheets += 1
        }
    }

    /// The notifications-off prompt an agent's notification can raise:
    /// Return and Escape answer Not Now, never Open Settings.
    func testTheNotificationsPromptsReturnKeySaysNotNow() throws {
        let store = TerminalNotificationStore.shared
        defer { store.resetNotificationSettingsPromptHooksForTesting() }
        let spy = SheetSpy()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        store.configureNotificationSettingsPromptHooksForTesting(
            windowProvider: { window }, alertFactory: { spy },
            scheduler: { _, block in block() }, urlOpener: { _ in XCTFail("opened settings") },
            qaPolicyProvider: { .off }
        )
        store.promptToEnableNotificationsForTesting()
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        XCTAssertEqual(spy.sheets, 1)
        XCTAssertEqual(spy.buttons.count, 2)
        XCTAssertEqual(spy.buttons.map(\.keyEquivalent), ["", "\r"], "Return does not answer Not Now")
        let escape = spy.accessoryView?.subviews.compactMap { $0 as? NSButton }.first { $0.keyEquivalent == "\u{1b}" }
        XCTAssertTrue(escape?.target === spy.buttons.last, "Escape does not answer Not Now")
    }
}

/// C11-721: the `c11Only` caller rule, through the accept-side path the listener
/// runs (`acceptedPeer`, then `serveAcceptedClient`), on a real listening socket
/// with real client processes. Each client is a `/bin/zsh` that opens the socket
/// itself, so the kernel names that process as the peer. Only the command
/// executor is a stand-in; nothing here touches a running c11.
@MainActor
final class SocketCallerRuleTests: XCTestCase {
    private var folder: URL!
    private var listener: Int32 = -1
    private var socketPath: String { folder.appendingPathComponent("s").path }

    private static let connectAndSend = #"zmodload zsh/net/socket && zsocket "$1" && fd=$REPLY && print -r -u $fd -- "$2""#
    /// Sends one command, waits for its reply and prints it.
    private static let waitsForReply = connectAndSend + #" && IFS= read -r -u $fd line && print -r -- "$line""#
    /// Sends one command and closes its end at once.
    private static let closesAtOnce = connectAndSend + #" && exec {fd}>&-"#
    /// Sends one command, then closes its end when its input closes.
    private static let closesOnCue = connectAndSend + #" && { IFS= read -r cue; exec {fd}>&- }"#
    /// A shell that runs the waiting client as its child and stays its parent.
    private static let parentOfWaitingClient = #"/bin/zsh -f -c "$3" c11-test-client "$1" "$2"; print -r -- "child=$?""#
    /// Lives until its input closes, without running anything.
    private static let idles = "IFS= read -r line; :"

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-gate-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let path = Array(socketPath.utf8)
        XCTAssertLessThan(path.count, capacity)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.prefix(capacity - 1)) }
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard listener >= 0, bound == 0, listen(listener, 8) == 0 else { throw posixError("listen") }
    }

    override func tearDownWithError() throws {
        if listener >= 0 { close(listener) }
        if let folder { try? FileManager.default.removeItem(at: folder) }
        try super.tearDownWithError()
    }

    // MARK: - A caller c11 cannot identify

    func testACallerGoneBeforeC11AcceptsIsDroppedUnread() throws {
        let client = try spawn(Self.closesAtOnce, "new_workspace")
        client.process.waitUntilExit()
        XCTAssertEqual(client.process.terminationStatus, 0)

        var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&waiting, 1, 5_000), 1)
        let socket = accept(listener, nil, nil)
        XCTAssertGreaterThanOrEqual(socket, 0)
        defer { close(socket) }
        var byte: UInt8 = 0
        XCTAssertEqual(recv(socket, &byte, 1, MSG_PEEK | MSG_DONTWAIT), 1, "its command is waiting in the socket")
        XCTAssertNil(TerminalController.prepareAcceptedSocket(socket, c11Only: true), "the listener drops it before any worker reads that command")
    }

    func testACallerThatClosesBeforeC11ReadsWhoItIsRunsNothingInC11Only() throws {
        // The caller is still connected when c11 accepts and prepares the
        // socket, and has closed by the time c11 reads who it is.
        let client = try spawn(Self.closesOnCue, "new_workspace")
        let connection = try acceptConnection(beforeReadingPeer: { client.finish() })
        XCTAssertEqual(client.process.terminationStatus, 0)
        XCTAssertNil(connection.peer.pid, "a peer that has closed has no readable pid")
        let served = serve(connection, mode: .c11Only)
        XCTAssertEqual(served.executed, [], "its command was waiting in the socket and must not run")
        XCTAssertTrue(served.gate.asked.isEmpty, "there is no process to judge by ancestry or ownership")

        // The same caller under a mode that asks for no ancestry: the command
        // is there, and it is that mode's to run.
        let again = try spawn(Self.closesOnCue, "new_workspace")
        let open = serve(try acceptConnection(beforeReadingPeer: { again.finish() }), mode: .automation)
        XCTAssertEqual(open.executed, ["new_workspace"])
    }

    func testACallerThatWaitsForItsReplyIsIdentifiedAndAnswered() throws {
        let client = try spawn(Self.waitsForReply, "report_pwd /tmp")
        let connection = try acceptConnection()
        XCTAssertEqual(connection.peer.pid, client.process.processIdentifier)
        XCTAssertNotNil(connection.peer.process?.startTime)

        let served = serve(connection, mode: .c11Only)
        XCTAssertEqual(served.executed, ["report_pwd /tmp"])
        XCTAssertEqual(try client.output(), "OK ran\n", "the client read its reply before closing")
    }

    // MARK: - Ancestry

    func testADescendantOfC11IsAdmittedByAncestryWhileItIsTheProcessSeenAtAccept() throws {
        // This test process stands for c11; the client is its child.
        let client = try spawn(Self.waitsForReply, "ping")
        let served = serve(try acceptConnection(), mode: .c11Only)
        XCTAssertEqual(served.gate.asked.map(\.requiresOwnership), [false], "ancestry alone admits it")
        XCTAssertEqual(served.executed, ["ping"])
        XCTAssertEqual(try client.output(), "OK ran\n")

        // The same pid with another start time is not the process c11 saw at
        // accept, so its ancestry does not count.
        let second = try spawn(Self.waitsForReply, "ping")
        let accepted = try acceptConnection()
        let pid = try XCTUnwrap(accepted.peer.pid)
        let start = try XCTUnwrap(accepted.peer.process?.startTime)
        let other = TerminalController.AcceptedPeer(pid: pid, process: .init(pid: pid, startTime: start + 1))
        let reused = serve((accepted.socket, other), mode: .c11Only)
        XCTAssertEqual(reused.gate.asked.map(\.requiresOwnership), [true])
        XCTAssertEqual(reused.executed, [])
        XCTAssertTrue(try second.output().hasPrefix("ERROR: hc_caller_not_owned"))
    }

    // MARK: - hc ownership

    func testAProcessInATerminalC11sCoreHoldsIsAdmittedByOwnership() throws {
        // c11 is some other process; the client's parent is a terminal root the
        // core reports as running. Every kernel fact the walk reads is real.
        let c11 = try spawn(Self.idles, "")
        defer { c11.finish() }
        let terminal = try spawn(Self.parentOfWaitingClient, "report_pwd /tmp", extra: [Self.waitsForReply])
        let connection = try acceptConnection()
        XCTAssertNotEqual(connection.peer.pid, terminal.process.processIdentifier, "the caller is the terminal's child")

        let engine = HCAdmissionEngine(inventory: CoreInventory(terminalPIDs: [terminal.process.processIdentifier]))
        let served = serve(connection, mode: .c11Only, c11Root: c11.process.processIdentifier, engine: engine)
        XCTAssertEqual(served.gate.asked.map(\.requiresOwnership), [true], "not a descendant, so ownership decides")
        XCTAssertEqual(served.executed, ["report_pwd /tmp"])
        XCTAssertEqual(try terminal.output(), "OK ran\nchild=0\n")
    }

    func testAncestryStopsAtAParentThatStartedAfterItsChild() {
        typealias Link = TerminalController.ProcessLink
        // 300 is a child of 200, which is a child of 100.
        var table: [pid_t: Link] = [
            100: Link(parent: 1, startMicroseconds: 5),
            200: Link(parent: 100, startMicroseconds: 10),
            300: Link(parent: 200, startMicroseconds: 20),
        ]
        XCTAssertTrue(TerminalController.descends(300, from: 100, lookup: { table[$0] }))
        XCTAssertTrue(TerminalController.descends(100, from: 100, lookup: { table[$0] }))
        XCTAssertFalse(TerminalController.descends(100, from: 300, lookup: { table[$0] }))
        XCTAssertFalse(TerminalController.descends(999, from: 100, lookup: { table[$0] }), "a process nobody can read")

        // 200 died and another process took its number: it started after 300 did.
        table[200] = Link(parent: 100, startMicroseconds: 30)
        XCTAssertFalse(TerminalController.descends(300, from: 100, lookup: { table[$0] }))
    }

    func testAnUnrelatedSameUserProcessIsRefused() throws {
        // The core holds a terminal, and the caller is not in it or under c11.
        let c11 = try spawn(Self.idles, "")
        defer { c11.finish() }
        let terminal = try spawn(Self.idles, "")
        defer { terminal.finish() }
        let client = try spawn(Self.waitsForReply, "new_workspace")

        let engine = HCAdmissionEngine(inventory: CoreInventory(terminalPIDs: [terminal.process.processIdentifier]))
        let served = serve(try acceptConnection(), mode: .c11Only, c11Root: c11.process.processIdentifier, engine: engine)
        XCTAssertEqual(served.gate.asked.map(\.requiresOwnership), [true])
        XCTAssertEqual(served.executed, [])
        // Held for the one inventory refresh a new caller gets, or refused; never run.
        let reply = try client.output()
        XCTAssertTrue(reply.hasPrefix("ERROR: hc_inventory_pending") || reply.hasPrefix("ERROR: hc_caller_not_owned"), reply)
    }

    // MARK: - Harness

    private final class Client {
        let process: Process
        private let stdout = Pipe()
        private let stdin = Pipe()

        init(script: String, arguments: [String]) throws {
            process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-f", "-c", script, "c11-test-client"] + arguments
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            process.standardInput = stdin
            try process.run()
        }

        /// Everything the client printed, once it has exited on its own.
        func output() throws -> String {
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }

        /// Ends an idling client by closing its input; no signal is sent.
        func finish() {
            try? stdin.fileHandleForWriting.close()
            process.waitUntilExit()
        }
    }

    private func spawn(_ script: String, _ command: String, extra: [String] = []) throws -> Client {
        try Client(script: script, arguments: [socketPath, command] + extra)
    }

    /// Accepts as the listener does: the socket is configured, then the peer is
    /// read. `beforeReadingPeer` runs between those two steps.
    private func acceptConnection(
        beforeReadingPeer: (() -> Void)? = nil
    ) throws -> (socket: Int32, peer: TerminalController.AcceptedPeer) {
        var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&waiting, 1, 5_000) == 1 else { throw posixError("poll") }
        let socket = accept(listener, nil, nil)
        guard socket >= 0 else { throw posixError("accept") }
        guard let beforeReadingPeer else {
            guard let peer = TerminalController.prepareAcceptedSocket(socket, c11Only: true) else { throw posixError("prepare") }
            return (socket, peer)
        }
        guard TerminalController.configureAcceptedClientSocket(socket) else { throw posixError("configure") }
        beforeReadingPeer()
        return (socket, TerminalController.acceptedPeer(of: socket))
    }

    /// What the ownership check was asked, in order.
    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var questions: [(peer: HCProcessIdentity?, requiresOwnership: Bool)] = []
        var asked: [(peer: HCProcessIdentity?, requiresOwnership: Bool)] {
            lock.lock(); defer { lock.unlock() }; return questions
        }
        func record(_ peer: HCProcessIdentity?, _ requiresOwnership: Bool) {
            lock.lock(); questions.append((peer, requiresOwnership)); lock.unlock()
        }
    }

    /// Serves one accepted connection to its end. Without `engine`, ownership
    /// answers as a c11 whose core holds no terminal for the caller.
    private func serve(
        _ connection: (socket: Int32, peer: TerminalController.AcceptedPeer),
        mode: SocketControlMode,
        c11Root: pid_t? = nil,
        engine: HCAdmissionEngine? = nil
    ) -> (executed: [String], gate: Gate) {
        let controller = TerminalController.makeForTesting()
        controller.accessMode = mode
        let gate = Gate()
        var executed: [String] = []
        controller.serveAcceptedClient(
            connection.socket,
            peer: connection.peer,
            c11Root: c11Root,
            ownership: { peer, requiresOwnership in
                gate.record(peer, requiresOwnership)
                guard let engine else {
                    return HCAdmissionCheck(decision: requiresOwnership ? .notOwned : .admitted, inventory: nil)
                }
                return Self.ask(engine, peer: peer, requiresOwnership: requiresOwnership)
            },
            shouldContinue: { true },
            execute: { command in
                executed.append(command)
                return "OK ran"
            }
        )
        close(connection.socket)
        return (executed, gate)
    }

    /// The engine's answer, waited for as the socket worker waits for it.
    private nonisolated static func ask(_ engine: HCAdmissionEngine, peer: HCProcessIdentity?, requiresOwnership: Bool) -> HCAdmissionCheck {
        final class Answer: @unchecked Sendable {
            private let lock = NSLock()
            private var value = HCAdmissionCheck.pending
            func set(_ value: HCAdmissionCheck) { lock.lock(); self.value = value; lock.unlock() }
            func get() -> HCAdmissionCheck { lock.lock(); defer { lock.unlock() }; return value }
        }
        let answer = Answer()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            answer.set(await engine.check(peer: peer, requiresOwnership: requiresOwnership))
            done.signal()
        }
        done.wait()
        return answer.get()
    }

    /// A ready core that reports one running local terminal per pid.
    private actor CoreInventory: HCInventorySource {
        private let value: HCInventorySnapshot

        init(terminalPIDs: [pid_t]) {
            let revision = HCRevision(connectionGeneration: 1, sequence: 1)
            let build = HCBuildIdentity(
                pin: .current, executablePath: "/owned/hc",
                fileIdentity: HCFileIdentity(device: 1, inode: 2, size: 3, modifiedSeconds: 4, modifiedNanoseconds: 0),
                process: HCProcessIdentity(pid: 50, startTimeMicroseconds: 1), coreID: "own", protocolGeneration: 1
            )
            let records = terminalPIDs.enumerated().map { index, pid in
                HCTerminalRecord(key: HCTerminalKey(owningCoreID: "own", localAddress: "t\(index)"), state: .running,
                                 machineAvailability: .local, pid: pid, localProcessIdentity: nil)
            }
            value = HCInventorySnapshot(readiness: .ready(revision), revision: revision,
                                        records: Dictionary(uniqueKeysWithValues: records.map { ($0.key, $0) }),
                                        buildIdentity: build, panelBindings: [:])
        }

        func snapshot() -> HCInventorySnapshot { value }
        func refresh() -> HCInventorySnapshot { value }
        nonisolated func observe(on queue: DispatchQueue, handler: @escaping @Sendable (HCInventorySnapshot) -> Void) -> HCObservation {
            HCObservation()
        }
    }

    private func posixError(_ operation: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "\(operation) failed"])
    }
}

/// C11-721 (from C11-724): how much of an unfinished command a connection may
/// make c11 hold, through the connection loop over a real socketpair. A second
/// thread writes, because a socketpair holds only a few kilobytes.
@MainActor
final class SocketReaderBoundTests: XCTestCase {
    private let small = TerminalController.SocketReaderBounds(lineBytes: 1 << 20, unadmittedBytes: 32 << 10)
    private let refused = HCAdmissionCheck(decision: .notOwned, inventory: nil)
    private let admitted = HCAdmissionCheck(decision: .admitted, inventory: nil)
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        SocketControlPasswordStore.resetLazyKeychainFallbackCacheForTests()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-reader-bound-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        SocketControlPasswordStore.resetLazyKeychainFallbackCacheForTests()
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try super.tearDownWithError()
    }

    func testAnUnadmittedConnectionIsRefusedAtItsBoundBeforeTheRestIsRead() throws {
        // Half a megabyte with no newline, from a caller the gate refuses.
        let session = try converse(sending: [Data(repeating: 0x61, count: 512 << 10)], admission: refused, bounds: small)
        XCTAssertEqual(session.executed, [])
        XCTAssertEqual(session.responses.count, 1)
        XCTAssertTrue(session.responses[0].hasPrefix("ERROR: hc_caller_not_owned"), session.responses[0])
        XCTAssertLessThan(session.written, 256 << 10, "c11 stopped reading near its bound, not at the end")
    }

    func testAnAdmittedConnectionPassesThatBoundAndIsHeldToTheLineBound() throws {
        // A 256 KiB command arrives whole; one past the line bound is refused unrun.
        let whole = Data(repeating: 0x62, count: 256 << 10)
        let tooLong = Data(repeating: 0x63, count: (1 << 20) + (512 << 10))
        let session = try converse(sending: [whole + Data([0x0A]), tooLong], admission: admitted, bounds: small)
        XCTAssertEqual(session.executed.map(\.utf8.count), [256 << 10], "a command under the line bound is not cut")
        XCTAssertEqual(session.responses.count, 2)
        XCTAssertEqual(session.responses[0], "OK ran")
        XCTAssertTrue(session.responses[1].hasPrefix("ERROR: request_too_large"), session.responses[1])
        XCTAssertLessThan(session.written, whole.count + 1 + tooLong.count)
    }

    func testPasswordModeHoldsAConnectionToTheSmallBoundUntilItsLogin() throws {
        let junk = Data(repeating: 0x64, count: 512 << 10)
        let before = try converse(sending: [junk], mode: .password, admission: admitted, bounds: small)
        XCTAssertEqual(before.executed, [])
        XCTAssertEqual(before.responses, ["ERROR: Authentication required — send auth <password> first"])
        XCTAssertLessThan(before.written, 256 << 10)

        let after = try converse(sending: [Data("auth hunter2\n".utf8), junk + Data([0x0A])], mode: .password,
                                 admission: admitted, bounds: small)
        XCTAssertEqual(after.responses, ["OK: Authenticated", "OK ran"])
        XCTAssertEqual(after.executed.map(\.utf8.count), [junk.count])
    }

    func testALargeCommandWaitsWhileItsAnswerIsNotYet() throws {
        // The inventory is still loading for the first three asks. A command
        // past the small bound is held, not refused, and then runs whole.
        var asks = 0
        let admitted = admitted
        let line = Data(repeating: 0x66, count: 64 << 10)
        let session = try converse(sending: [line + Data([0x0A])], admission: .pending, asking: {
            asks += 1
            return asks <= 3 ? .pending : admitted
        }, bounds: small)
        XCTAssertEqual(session.executed.map(\.utf8.count), [line.count])
        XCTAssertEqual(session.responses, ["OK ran"])
        XCTAssertGreaterThan(asks, 3)
    }

    func testALargeCommandIsRefusedOnceNotYetOutlastsTheWait() throws {
        var bounds = small
        bounds.pendingWait = 0.2
        var asks = 0
        let session = try converse(sending: [Data(repeating: 0x67, count: 512 << 10)], admission: .pending, asking: {
            asks += 1
            return .pending
        }, bounds: bounds)
        XCTAssertEqual(session.executed, [])
        XCTAssertEqual(session.responses.count, 1)
        XCTAssertTrue(session.responses[0].hasPrefix("ERROR: hc_inventory_pending"), session.responses[0])
        XCTAssertLessThan(session.written, 256 << 10, "c11 read no more of the line while it waited")
        XCTAssertGreaterThan(asks, 1, "the answer was asked again before the wait ended")
    }

    func testTheShippedBoundsCarryTheLargestCommandC11Sends() throws {
        // The largest command c11's own clients send is a JSON blueprint,
        // which stops at 16 MiB and can double when its text is escaped.
        let line = Data(repeating: 0x65, count: (32 << 20) + 1024)
        let session = try converse(sending: [line + Data([0x0A])], admission: admitted, bounds: .shipped)
        XCTAssertEqual(session.executed.map(\.utf8.count), [line.count])
        XCTAssertEqual(session.responses, ["OK ran"])
    }

    // MARK: - Harness

    /// One connection: a writer thread sends `chunks` and half-closes, the loop
    /// serves to its end on this thread, and the result is every response line,
    /// every command that reached the executor, and how many bytes the writer
    /// got in before the connection closed under it.
    private func converse(
        sending chunks: [Data],
        mode: SocketControlMode = .automation,
        admission: HCAdmissionCheck,
        asking: (() -> HCAdmissionCheck)? = nil,
        bounds: TerminalController.SocketReaderBounds
    ) throws -> (responses: [String], executed: [String], written: Int) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw posixError("socketpair") }
        let client = fds[0], server = fds[1]
        defer { close(client) }
        guard TerminalController.configureAcceptedClientSocket(client),
              TerminalController.configureAcceptedClientSocket(server) else { throw posixError("setsockopt") }

        final class Written: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func add(_ more: Int) { lock.lock(); count += more; lock.unlock() }
            var total: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let written = Written()
        let payload = chunks.reduce(Data(), +)
        let writerDone = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            payload.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let sent = send(client, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                    guard sent > 0 else { break }
                    offset += sent
                    written.add(sent)
                }
            }
            shutdown(client, SHUT_WR)
            writerDone.signal()
        }

        let fileURL = tempDir.appendingPathComponent("socket-control-password-\(UUID().uuidString)", isDirectory: false)
        try SocketControlPasswordStore.savePassword("hunter2", fileURL: fileURL)
        let controller = TerminalController.makeForTesting(socketPasswordSource: .init(
            environment: { [:] }, fileURL: fileURL, loadKeychainPassword: { nil }
        ))
        controller.accessMode = mode
        var executed: [String] = []
        controller.serveClientCommandLines(
            socket: server,
            callerTTYDevice: nil,
            admission: asking ?? { admission },
            bounds: bounds,
            shouldContinue: { true },
            execute: { command in
                executed.append(command)
                return "OK ran"
            }
        )
        close(server)
        writerDone.wait()

        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = read(client, &buffer, buffer.count)
            if count <= 0 { break }
            output.append(contentsOf: buffer[0..<count])
        }
        let lines = String(decoding: output, as: UTF8.self).split(separator: "\n").map(String.init)
        return (lines, executed, written.total)
    }

    private func posixError(_ operation: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "\(operation) failed"])
    }
}
