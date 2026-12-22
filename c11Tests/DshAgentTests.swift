import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

/// DeepSeek Harness (`dsh`) as a c11 agent. The console's rows come from
/// `tests/fixtures/dsh-console-screens.json`, which the plugin's own tests
/// draw against (`tests/test_dsh_plugin.mjs`), so the writer and these readers
/// cannot drift apart.
final class DshAgentTests: XCTestCase {
    private static let sessionID = "session-019f0b94-be86-7000-bf88-d9b6dcae2616"

    // MARK: Launch and resume lines

    private func plan(command: String? = nil, model: String? = nil, promptFile: String? = nil) throws -> AgentLaunchPlan {
        var request = AgentLaunchRequest(kind: "dsh")
        request.model = model
        request.commandOverride = command
        if promptFile != nil { request.prompt = "the brief" }
        return try AgentLaunchPlanner.plan(request: request, userDefault: .factory, projectConfig: nil,
                                           userTemplate: nil, promptFilePath: promptFile).get()
    }

    func testLaunchLineCarriesModelAndBriefInTheEnvironment() throws {
        XCTAssertEqual(try plan().launchLine, "DSH_PERMISSION_MODE=danger-full-access dsh web --no-open --port 0")
        let full = try plan(model: "openrouter/deepseek/deepseek-v4", promptFile: "/tmp/it's a brief.md")
        XCTAssertEqual(full.launchLine,
            "DSH_PERMISSION_MODE=danger-full-access C11_DSH_MODEL=openrouter/deepseek/deepseek-v4 "
            + "C11_AGENT_PROMPT='Read the file at /tmp/it'\\''s a brief.md. It is your brief.' dsh web --no-open --port 0")
        XCTAssertNil(full.delayedPrompt, "nothing is typed after boot")
        // A model the operator put in the command stays theirs.
        let pinned = try plan(command: "C11_DSH_MODEL=a/b dsh web", model: "c/d")
        XCTAssertEqual(pinned.launchLine, "C11_DSH_MODEL=a/b dsh web")
        XCTAssertFalse(pinned.warnings.isEmpty)
    }

    /// Shell text in front of the program must stay in front of it, quoted
    /// separators included.
    func testAssignmentsLandInFrontOfTheLastProgram() {
        for (command, expected) in [
            ("dsh web", "X=1 dsh web"),
            ("A='1 2' dsh web", "A='1 2' X=1 dsh web"),
            ("cd '/a && b; c' && A=1 dsh web", "cd '/a && b; c' && A=1 X=1 dsh web"),
            ("export M='it'\\''s; here'; dsh web", "export M='it'\\''s; here'; X=1 dsh web"),
            ("nice dsh --flag=1", "X=1 nice dsh --flag=1"),
        ] {
            XCTAssertEqual(LaunchEnvironmentPrefix.inserting("X=1", into: command), expected)
        }
        let tab = DefaultAgentLaunchComposition.plan(agent: .dsh, bareCommand: "dsh web", cwd: "/w", promptFilePath: "/b.md")
        XCTAssertEqual(tab.launchLine, "cd '/w' && C11_AGENT_PROMPT='Read the file at /b.md. It is your brief.' dsh web")
        XCTAssertNil(tab.delayedPrompt)
    }

    func testAutoApproveKeepsAnOperatorsOwnMode() {
        XCTAssertEqual(AgentAutoApprove.applying(toCommand: "dsh web", kind: "dsh"),
                       "DSH_PERMISSION_MODE=danger-full-access dsh web")
        XCTAssertEqual(AgentAutoApprove.applying(toCommand: "DSH_PERMISSION_MODE=ask dsh web", kind: "dsh"),
                       "DSH_PERMISSION_MODE=ask dsh web")
    }

    private func ref(id: String = sessionID, cwd: String? = "/tmp/work tree", state: ConversationState = .alive,
                     directory: String? = nil) -> ConversationRef {
        ConversationRef(kind: "dsh", id: id, placeholder: false, cwd: cwd, capturedAt: Date(), capturedVia: .hook,
                        state: state, payload: directory.map { [DshStrategy.sessionDirectoryPayloadKey: .string($0)] })
    }

    func testResumeNamesTheExactSessionFromItsFolder() {
        XCTAssertEqual(DshStrategy().resume(ref: ref()), .typeCommand(
            text: "cd '/tmp/work tree' && DSH_PERMISSION_MODE=danger-full-access C11_DSH_SESSION='\(Self.sessionID)' "
                + "dsh web --no-open --port 0",
            submitWithReturn: true))
        for refused in [ref(id: "019f0b94-be86-7000-bf88-d9b6dcae2616"), ref(id: Self.sessionID + "\n"),
                        ref(id: "session-x'; rm"), ref(cwd: "/tmp/a\u{1B}b"), ref(state: .unknown)] {
            guard case .skip = DshStrategy().resume(ref: refused) else {
                XCTFail("typed a resume for \(refused.id) in \(refused.cwd ?? "nil")"); continue
            }
        }
    }

    func testStoredSessionIsVerifiedByItsFolder() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = DefaultConversationFilesystem()
        XCTAssertEqual(DshStrategy().transcriptExists(for: ref(directory: directory.path), filesystem: files), true)
        XCTAssertEqual(DshStrategy().transcriptExists(for: ref(directory: directory.path + "-gone"), filesystem: files), false)
        XCTAssertNil(DshStrategy().transcriptExists(for: ref(), filesystem: files))
    }

    // MARK: Identity

    /// `dsh` is also a distributed shell: only the harness's node process counts.
    func testOnlyTheNodeHarnessIsDetected() {
        let package = "/opt/lib/node_modules/@deepseek-ai/dsh/lib/bin.js"
        XCTAssertEqual(AgentDetector.classify(comm: "node", args: "node \(package) web --no-open"), "dsh")
        XCTAssertEqual(AgentDetector.classify(comm: "node", args: "node /opt/homebrew/bin/dsh web --port 0"), "dsh")
        XCTAssertNotEqual(AgentDetector.classify(comm: "dsh", args: "dsh -a uptime"), "dsh")

        func started(_ executable: String, _ arguments: [String]) -> Bool {
            let process = AgentStartupProbe.ProcessSnapshot(pid: 42, processGroup: 42, executablePath: executable,
                                                            arguments: arguments)
            return AgentStartupProbe.identifiedProcess(
                in: .init(foregroundGroup: 42, processes: [process]), expectedKind: "dsh") != nil
        }
        XCTAssertTrue(started("/opt/homebrew/bin/node", ["node", package, "web"]))
        XCTAssertTrue(started("/opt/homebrew/bin/node", ["node", "/opt/homebrew/bin/dsh", "web"]))
        XCTAssertFalse(started("/usr/local/bin/dsh", ["dsh", "web"]))
        XCTAssertFalse(started("/opt/homebrew/bin/node", ["node", "/srv/app.js", "/opt/homebrew/bin/dsh"]))
    }

    // MARK: The prompt row

    private struct Fixtures: Decodable {
        struct Prompt: Decodable { let name: String, cols: Int, draft: String, row: String, cursorX: Int, reads: String }
        struct Reply: Decodable { let name: String, lines: [String], reply: String?, state: String }
        let prompt: [Prompt]
        let replies: [Reply]
    }

    private func fixtures() throws -> Fixtures {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tests/fixtures/dsh-console-screens.json")
        return try JSONDecoder().decode(Fixtures.self, from: Data(contentsOf: url))
    }

    /// Rows as the terminal reports them: one cell per column, padded to the
    /// width, a wide character followed by an empty cell.
    private func screen(_ rows: [String], cols: Int, cursorX: Int, cursorRow: Int = 0,
                        wrapped: Bool = false, faint: Bool = false) -> PromptRegionSnapshot {
        var text = Data()
        var cells: [PromptRegionCell] = []
        var regionRows: [PromptRegionRow] = []
        for (index, row) in rows.enumerated() {
            let start = cells.count
            func add(_ value: String) {
                cells.append(PromptRegionCell(textOffset: text.count, textLength: value.utf8.count, faint: faint))
                text.append(contentsOf: value.utf8)
            }
            for scalar in row.unicodeScalars {
                add(String(scalar))
                if (0x2E80...0xFFDC).contains(scalar.value) { add("") }
            }
            while cells.count - start < cols { add(" ") }
            regionRows.append(PromptRegionRow(screenY: index, cellRange: start..<cells.count,
                                              softWrap: wrapped && index == cursorRow, wrapContinuation: false))
        }
        return PromptRegionSnapshot(cursorX: cursorX, cursorY: cursorRow, cursorPendingWrap: false, complete: true,
                                    rows: regionRows, cells: cells, text: text)
    }

    func testEveryConsoleRowReadsAsWhatWasTyped() throws {
        let cases = try fixtures().prompt
        XCTAssertFalse(cases.isEmpty)
        for item in cases {
            let region = screen(["• earlier", item.row, ""], cols: item.cols, cursorX: item.cursorX, cursorRow: 1)
            let state = PromptInputClassifier.classify(region, harness: "dsh").state
            XCTAssertEqual(state.rawValue, item.reads, item.name)
            guard state == .draft else { continue }
            let composer = PromptInputClassifier.composerText(region, harness: "dsh")
            func compare(_ expected: String) -> FeedAnswerComposerCheck {
                FeedAnswerComposerCheck.compare(state: state, composer: composer, expected: expected)
            }
            let hidden = item.row == "› …"
            XCTAssertEqual(compare(item.draft), hidden ? .notVisible : .matches, item.name)
            guard !hidden else { continue }
            XCTAssertNotEqual(compare(item.draft + "x"), .matches, "\(item.name): more was sent than is shown")
            XCTAssertNotEqual(compare("x" + item.draft), .matches, "\(item.name): a different count is hidden")
            XCTAssertEqual(compare(String(item.draft.dropLast()) + "\u{1}"), .changed, "\(item.name): another tail")
        }
    }

    func testAnythingButTheConsolesOwnRowIsUnknown() {
        func state(_ region: PromptRegionSnapshot) -> PromptInputState {
            PromptInputClassifier.classify(region, harness: "dsh").state
        }
        XCTAssertEqual(state(screen(["› "], cols: 20, cursorX: 2)), .empty)
        XCTAssertEqual(state(screen(["› left behind"], cols: 20, cursorX: 2)), .draft, "text after the cursor")
        XCTAssertEqual(state(screen(["› ", "output"], cols: 20, cursorX: 2)), .unknown, "a row below")
        XCTAssertEqual(state(screen([" › "], cols: 20, cursorX: 3)), .unknown, "not at column 0")
        XCTAssertEqual(state(screen(["› "], cols: 20, cursorX: 1)), .unknown, "cursor inside the prefix")
        XCTAssertEqual(state(screen(["› "], cols: 20, cursorX: 2, wrapped: true)), .unknown)
        XCTAssertEqual(state(screen(["› "], cols: 20, cursorX: 2, faint: true)), .unknown)
        XCTAssertEqual(state(screen(["$ "], cols: 20, cursorX: 2)), .unknown, "a shell prompt")
    }

    /// A long line still being pasted is not yet the line, and not an edit.
    func testClippedDraftThatIsStillLandingIsNotVisibleYet() {
        func compare(_ composer: String) -> FeedAnswerComposerCheck {
            FeedAnswerComposerCheck.compare(state: .draft, composer: composer, expected: "abcdefghij")
        }
        XCTAssertEqual(compare("…6…ghij"), .matches)
        XCTAssertEqual(compare("…4…efgh"), .notVisible)
        XCTAssertEqual(compare("…5…ghij"), .changed)
        XCTAssertEqual(compare("…99999999999999999999…j"), .changed)
    }

    // MARK: Replies

    func testRepliesAreJudgedByTheirNeedsLine() throws {
        let cases = try fixtures().replies
        XCTAssertFalse(cases.isEmpty)
        XCTAssertTrue(WaitingCheckScreen.conventionHarnesses.contains("dsh"))
        for item in cases {
            XCTAssertTrue(WaitingCheckScreen.hasIdleComposer(lines: item.lines), item.name)
            XCTAssertFalse(WaitingCheckScreen.hasOpenChoicePrompt(lines: item.lines), item.name)
            XCTAssertFalse(WaitingCheckScreen.isBusy(lines: item.lines), item.name)
            XCTAssertEqual(WaitingCheckScreen.latestMessage(lines: item.lines) == nil, item.reply == nil, item.name)
            let outcome = WaitingCheckScreen.convention(lines: item.lines)?.outcome
            XCTAssertEqual(outcome?.rawValue ?? "interrupted", item.state, item.name)
        }
        // A turn that failed, or stopped on a person, after a reply said it was done.
        for stop in ["✗ dsh: the provider refused", "? dsh is waiting for an approval: bash."] {
            XCTAssertNil(WaitingCheckScreen.convention(lines: ["• Done.", "", "  Needs you: nothing", "", stop, "› "]), stop)
        }
    }

    // MARK: Reports

    private func report(_ kind: String, _ native: String, _ extra: [String: Any] = [:]) throws -> JournalDraft {
        var event: [String: Any] = [
            "schema_version": 1, "event_id": UUID().uuidString, "kind": kind, "emitted_at_ms": 1_000,
            "tab_id": JournalTestData.panel.uuidString, "workspace_id": JournalTestData.workspace.uuidString,
            "session_id": Self.sessionID, "agent_kind": "dsh", "source": "plugin", "adapter": "dsh_plugin",
            "native_event": native,
        ]
        event.merge(extra) { _, new in new }
        return try JournalDraft.decode(JSONSerialization.data(withJSONObject: event))
    }

    /// Every report the plugin sends, as it sends it, moves the panel where it says.
    func testPluginReportsMoveThePanel() throws {
        let request: [String: Any] = ["request_id": "r1"]
        let resumed: [String: Any] = ["request_id": "r1", "resolution": "resumed"]
        let start = ("agent.turn.started", "turn.started", [String: Any](), JournalPhase.working)
        let turns: [[(String, String, [String: Any], JournalPhase)]] = [
            [start, ("agent.turn.completed", "turn.completed", [:], .idle)],
            [start, ("agent.turn.interrupted", "turn.interrupted", [:], .idle)],
            [start, ("agent.error.reported", "session.error", ["reason_code": "session_failure"], .error)],
            [start, ("agent.approval.requested", "permission.asked", request, .blocked),
             ("agent.attention.resolved", "permission.replied", resumed, .working),
             ("agent.question.requested", "question.asked", request, .blocked),
             ("agent.attention.resolved", "question.replied", resumed, .working),
             ("agent.turn.completed", "turn.completed", [:], .idle)],
        ]
        var sequence: Int64 = 1
        var state = JournalTestData.fold(nil, try report("agent.session.started", "session.created"), seq: sequence).snapshot
        for turn in turns {
            for (kind, native, extra, phase) in turn {
                sequence += 1
                state = JournalTestData.fold(state, try report(kind, native, extra), seq: sequence).snapshot ?? state
                XCTAssertEqual(state?.phase, phase, "\(native) at \(sequence)")
            }
        }
    }

    /// The journal and `agent-hook` both report each edge. The second word on
    /// one edge neither opens another idle period nor leaves the panel working.
    func testBothReportsOfOneEdgeCountOnce() {
        var buffer = MailboxStdinBuffer()
        let panel = UUID()
        func gate(_ now: TimeInterval) -> MailboxStdinBuffer.PromptGate {
            buffer.promptGate(surfaceId: panel, isAgentKind: true, agentOwnsTerminal: true, journalTurnOpen: false,
                              now: Date(timeIntervalSince1970: now))
        }
        for (offset, atPrompt) in [(0.0, false), (0.1, false), (5, true)] {
            buffer.noteAgentTurn(surfaceId: panel, atPrompt: atPrompt, at: Date(timeIntervalSince1970: 100 + offset))
        }
        let first = buffer.noOpReturnMark(surfaceId: panel, at: Date(timeIntervalSince1970: 106)).turn
        buffer.noteAgentTurn(surfaceId: panel, atPrompt: true, at: Date(timeIntervalSince1970: 105.1))
        XCTAssertEqual(buffer.noOpReturnMark(surfaceId: panel, at: Date(timeIntervalSince1970: 106)).turn, first)
        XCTAssertEqual(gate(106), .open)
    }

    /// A turn end is judged from one panel's screen, so it counts only when
    /// the caller named the panel.
    func testTurnEndNotificationNeedsAPanel() {
        func origin(_ raw: String?, named: Bool) -> TerminalNotificationOrigin? {
            TerminalController.callerOrigin(params: raw.map { ["origin": $0] } ?? [:], namesPanel: named)
        }
        XCTAssertEqual(origin("turn_end", named: true), .turnEnd)
        XCTAssertNil(origin("turn_end", named: false))
        XCTAssertEqual(origin("needs_you", named: false), .needsYou)
        XCTAssertNil(origin("anything", named: true))
        XCTAssertNil(origin(nil, named: true))
    }

    // MARK: Closing

    /// Ghostty takes dsh's prompt row for an idle shell, so c11 asks on its own evidence.
    func testLiveDshAsksBeforeClosing() {
        func asks(_ kind: String?, owns: Bool, _ shell: Workspace.PanelShellActivityState?) -> Bool {
            Workspace.agentDrawsShellPrompt(kind: kind, ownsTerminal: owns, shellActivityState: shell)
        }
        XCTAssertTrue(asks("dsh", owns: true, .promptIdle), "the kernel outranks a stale shell report")
        XCTAssertTrue(asks("dsh", owns: false, nil), "started with no shell integration, nothing reported yet")
        XCTAssertFalse(asks("dsh", owns: false, .promptIdle), "dsh ended; the shell is back")
        XCTAssertFalse(asks("shell", owns: false, nil))
        XCTAssertFalse(asks("codex", owns: true, .promptIdle), "other agents keep Ghostty's answer")
    }
}
