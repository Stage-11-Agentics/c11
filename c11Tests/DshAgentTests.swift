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
        XCTAssertEqual(try plan().launchLine, "C11_DSH_PERMISSION_MODE=danger-full-access dsh web --no-open --port 0")
        let full = try plan(model: "openrouter/deepseek/deepseek-v4", promptFile: "/tmp/it's a brief.md")
        XCTAssertEqual(full.launchLine,
            "C11_DSH_PERMISSION_MODE=danger-full-access C11_DSH_MODEL=openrouter/deepseek/deepseek-v4 "
            + "C11_AGENT_PROMPT='Read the file at /tmp/it'\\''s a brief.md. It is your brief.' dsh web --no-open --port 0")
        XCTAssertNil(full.delayedPrompt, "nothing is typed after boot")
        // A model the operator put in the command stays theirs.
        let pinned = try plan(command: "C11_DSH_MODEL=a/b dsh web", model: "c/d")
        XCTAssertEqual(pinned.launchLine, "C11_DSH_MODEL=a/b dsh web")
        XCTAssertFalse(pinned.warnings.isEmpty)
    }

    /// The value reaches dsh wherever dsh stands in the line (`^` below), and a
    /// line with no one place for it has none.
    func testAssignmentsLandInFrontOfDsh() {
        for marked in [
            "^dsh web", "A='1 2' ^dsh web", "cd '/a && b; c' && A=1 ^dsh web", "export M='it'\\''s; here'; ^dsh web",
            "^dsh web || true", "^dsh web; true", "^dsh web;", "^dsh web & ", "^dsh web 2>&1 | tee /tmp/dsh",
            "^dsh web # first; then dsh", "# don't; stop\n^dsh web", "A=$(x; y) ^dsh web", "A=\"$(x \")\"; dsh)\" ^dsh web",
            "A=`x; dsh` ^dsh web", "(cd /src/dsh && ^dsh web)", "if true; then ^dsh web; fi", "cd /src/dsh; ^/opt/bin/dsh web",
            "command -v dsh && ^dsh web", "cd /x; ^nice -n 5 dsh web", "cd /x; ^npx @deepseek-ai/dsh@0.3 web", "^my-dsh --flag=1",
        ] {
            let command = marked.replacingOccurrences(of: "^", with: "")
            XCTAssertEqual(LaunchEnvironmentPrefix.inserting("X=1", into: command, program: "dsh"),
                           marked.replacingOccurrences(of: "^", with: "X=1 "))
        }
        for command in ["dsh web; dsh web", "cd /src/dsh && ./start", "echo dsh; true", ""] {
            XCTAssertNil(LaunchEnvironmentPrefix.inserting("X=1", into: command, program: "dsh"), command)
        }
    }

    func testALaunchThatCannotCarryItsBriefIsRefused() throws {
        XCTAssertEqual(try plan(command: "dsh web || true", promptFile: "/b.md").launchLine,
                       "C11_AGENT_PROMPT='Read the file at /b.md. It is your brief.' dsh web || true")
        XCTAssertThrowsError(try plan(command: "cd /src && ./start", promptFile: "/b.md")) {
            XCTAssertEqual($0 as? AgentLaunchPlanError, .ambiguousProgram("dsh"))
        }
        let tab = DefaultAgentLaunchComposition.plan(agent: .dsh, bareCommand: "dsh web", cwd: "/w", promptFilePath: "/b.md")
        XCTAssertEqual(tab.launchLine, "cd '/w' && C11_AGENT_PROMPT='Read the file at /b.md. It is your brief.' dsh web")
        XCTAssertNil(tab.delayedPrompt)
    }

    func testAutoApproveKeepsAnOperatorsOwnMode() {
        XCTAssertEqual(AgentAutoApprove.applying(toCommand: "dsh web", kind: "dsh"),
                       "C11_DSH_PERMISSION_MODE=danger-full-access dsh web")
        XCTAssertEqual(AgentAutoApprove.applying(toCommand: "DSH_PERMISSION_MODE=ask dsh web", kind: "dsh"),
                       "DSH_PERMISSION_MODE=ask dsh web")
        XCTAssertEqual(AgentAutoApprove.applying(toCommand: "C11_DSH_PERMISSION_MODE=ask dsh web", kind: "dsh"),
                       "C11_DSH_PERMISSION_MODE=ask dsh web")
    }

    private func ref(id: String = sessionID, cwd: String? = "/tmp/work tree", state: ConversationState = .alive,
                     directory: String? = nil) -> ConversationRef {
        ConversationRef(kind: "dsh", id: id, placeholder: false, cwd: cwd, capturedAt: Date(), capturedVia: .hook,
                        state: state, payload: directory.map { [DshStrategy.sessionDirectoryPayloadKey: .string($0)] })
    }

    func testResumeNamesTheExactSessionFromItsFolder() {
        XCTAssertEqual(DshStrategy().resume(ref: ref()), .typeCommand(
            text: "cd '/tmp/work tree' && C11_DSH_PERMISSION_MODE=danger-full-access C11_DSH_SESSION='\(Self.sessionID)' "
                + "dsh web --no-open --port 0",
            submitWithReturn: true))
        // The folder is typed whatever it is called; with none, dsh would run
        // without asking in whatever folder the shell is in.
        XCTAssertEqual(dshResumeCommand(id: Self.sessionID, cwd: "/tmp/it's; here "),
            "cd '/tmp/it'\\''s; here ' && C11_DSH_PERMISSION_MODE=danger-full-access C11_DSH_SESSION='\(Self.sessionID)' "
                + "dsh web --no-open --port 0")
        for refused in [ref(cwd: nil), ref(cwd: ""), ref(cwd: "work"), ref(id: "019f0b94-be86-7000-bf88-d9b6dcae2616"), ref(id: Self.sessionID + "\n"),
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
        for args in ["\(package) web --no-open", "/opt/homebrew/bin/dsh web --port 0", "/opt/homebrew/bin/dsh --profile web",
                     "/opt/homebrew/bin/dsh --profile=web", "--import /x/guard.mjs --no-warnings \(package) web",
                     "/src/claude-code/codex/bin/dsh web"] {
            XCTAssertEqual(AgentDetector.classify(comm: "node", args: "node " + args), "dsh", args)
        }
        XCTAssertEqual(AgentDetector.classify(comm: "/Users/x/claude/", args: "/Users/x/claude/bin/node \(package) web"), "dsh")
        for args in ["/opt/bin/npm install -g @deepseek-ai/dsh", "build.js /src/dsh web", "/src/build.js web /src/dsh", "\(package) headless", "\(package) plugin web",
                     "/opt/homebrew/bin/dsh", "/opt/homebrew/bin/dsh --profile acp web", "-e 1 /opt/homebrew/bin/dsh web",
                     "/src/@deepseek-ai/dsh/build.js web"] {
            XCTAssertEqual(AgentDetector.classify(comm: "node", args: "node " + args), "unknown", args)
        }
        XCTAssertEqual(AgentDetector.classify(comm: "dsh", args: "dsh web"), "unknown", "the distributed shell")
        XCTAssertEqual(AgentDetector.classify(comm: "node", args: "node /opt/bin/codex /src/dsh web"), "codex")

        func started(_ executable: String, _ arguments: [String]) -> Bool {
            let process = AgentStartupProbe.ProcessSnapshot(pid: 42, processGroup: 42, executablePath: executable,
                                                            arguments: arguments)
            return AgentStartupProbe.identifiedProcess(
                in: .init(foregroundGroup: 42, processes: [process]), expectedKind: "dsh") != nil
        }
        XCTAssertTrue(started("/opt/homebrew/bin/node", ["node", package, "web"]))
        XCTAssertTrue(started("/opt/homebrew/bin/node", ["node", "/opt/homebrew/bin/dsh", "web"]))
        XCTAssertTrue(started("/opt/homebrew/bin/node", ["node", "--import", "/x/guard.mjs", package, "web"]))
        XCTAssertFalse(started("/opt/homebrew/bin/node", ["node", package, "headless"]))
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

    /// A prompt that is there and cannot be read may hold a draft, so nothing is
    /// typed into it. With the console off there is no such row.
    func testASendIsRefusedAtAPromptThatCannotBeRead() {
        func decision(_ region: PromptRegionSnapshot, harness: String = "dsh", unguarded: Bool = false) -> SendInputGuardDecision {
            let read = PromptInputClassifier.classify(region, harness: harness)
            var typed = false
            let decision = SendInputGuard.perform(state: read.state, promptRowShown: read.promptRowShown,
                                                  allowUnguarded: unguarded) { typed = true }
            if case .deliver = decision { XCTAssertTrue(typed) } else { XCTAssertFalse(typed) }
            return decision
        }
        let unread = screen(["› half", "output"], cols: 20, cursorX: 6)
        XCTAssertEqual(decision(unread), .refuse(reason: "unknown_prompt"))
        XCTAssertEqual(decision(screen(["› x"], cols: 20, cursorX: 3, wrapped: true)), .refuse(reason: "unknown_prompt"))
        XCTAssertEqual(decision(unread, unguarded: true), .deliver(.overridden))
        XCTAssertEqual(decision(screen(["› "], cols: 20, cursorX: 2)), .deliver(.checked))
        XCTAssertEqual(decision(screen(["› 1", "listening on 4000", ""], cols: 20, cursorX: 0, cursorRow: 2)), .deliver(.unknown))
        XCTAssertEqual(decision(screen(["listening"], cols: 20, cursorX: 9)), .deliver(.unknown))
    }

    /// The console clears its row while it prints, so a read without a prompt may hide a draft: c11 looks again,
    /// then refuses. Only a dsh known to have no console is typed into unseen.
    func testASendThatNeverSeesTheDshPromptIsRefused() {
        func missing(_ state: PromptInputState = .unknown, harness: String? = "dsh", unguarded: Bool = false, looks: Int = 0,
                     off: Bool = false) -> SendInputGuard.MissingPrompt {
            SendInputGuard.missingPrompt(state: state, harness: harness, allowUnguarded: unguarded, looks: looks, consoleIsOff: off)
        }
        XCTAssertEqual(missing(), .lookAgain)
        XCTAssertEqual(missing(looks: 4), .lookAgain)
        XCTAssertEqual(missing(looks: 5), .refuse)
        XCTAssertEqual(missing(looks: 5, off: true), .deliver)
        XCTAssertEqual(missing(unguarded: true, looks: 5), .deliver)
        XCTAssertEqual(missing(.empty, looks: 5), .deliver)
        XCTAssertEqual(missing(harness: "codex", looks: 5), .deliver)
        XCTAssertEqual(missing(harness: nil, looks: 5), .deliver)
    }

    func testOnlyTheConsolesOwnCommandsStartNoTurn() {
        for line in ["/cancel", " /url\n", "/web"] { XCTAssertTrue(SendSubmitConfirmation.isLocalCommand(line, harness: "dsh"), line) }
        for line in ["/clear", "/url now", "/web now", "!ls", "!", "go"] {
            XCTAssertFalse(SendSubmitConfirmation.isLocalCommand(line, harness: "dsh"), line)
        }
        XCTAssertTrue(SendSubmitConfirmation.isLocalCommand("/clear", harness: "codex"))
        XCTAssertFalse(SendSubmitConfirmation.isLocalCommand("/tmp/url is a file", harness: "codex"))
    }

    /// A long line still being pasted is not yet the line, and not an edit.
    func testClippedDraftThatIsStillLandingIsNotVisibleYet() {
        func compare(_ composer: String) -> FeedAnswerComposerCheck {
            FeedAnswerComposerCheck.compare(state: .draft, composer: ClippedDraft.mark + composer, expected: "abcdefghij")
        }
        XCTAssertEqual(compare("…6…ghij"), .matches)
        XCTAssertEqual(compare("…4…efgh"), .notVisible)
        XCTAssertEqual(compare("…5…ghij"), .changed)
        XCTAssertEqual(compare("…99999999999999999999…j"), .changed)
    }

    /// The same characters in another agent's composer are the operator's own text: were they taken for c11's
    /// line, the doorbell's recovery would clear them.
    func testClippedDraftsAreReadOnlyFromDsh() {
        let line = MailboxDoorbell.text
        let clipped = "…5…" + String(line.unicodeScalars.dropFirst(5).map(Character.init))
        for (typed, dsh) in [(clipped, FeedAnswerComposerCheck.matches), ("…", .notVisible)] {
            func check(_ harness: String) -> FeedAnswerComposerCheck {
                let region = screen(["› " + typed], cols: 120, cursorX: 2 + typed.count)
                XCTAssertEqual(PromptInputClassifier.classify(region, harness: harness).state, .draft, harness)
                return FeedAnswerComposerCheck.compare(
                    state: .draft, composer: PromptInputClassifier.composerText(region, harness: harness), expected: line)
            }
            XCTAssertEqual(check("dsh"), dsh, typed)
            XCTAssertEqual(check("codex"), .changed, typed)
            XCTAssertEqual(check("claude-code"), .changed, typed)
        }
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

    /// A dsh that dies with a question open leaves the wait to the one that
    /// reopens the session, whether or not anything reported the end.
    func testAWaitEndsWithTheDshThatAsked() throws {
        var sequence: Int64 = 0
        var state: JournalSnapshot?
        func send(_ kind: String, _ native: String, _ extra: [String: Any] = [:]) throws {
            sequence += 1
            state = JournalTestData.fold(state, try report(kind, native, extra), seq: sequence).snapshot
        }
        func ask(_ id: String) throws { try send("agent.question.requested", "question.asked", ["request_id": id]) }
        func settle(_ id: String, _ how: String = "resumed") throws {
            try send("agent.attention.resolved", "question.replied", ["request_id": id, "resolution": how])
        }
        func created() throws { try send("agent.session.started", "session.created") }
        func started() throws { try send("agent.turn.started", "turn.started") }

        // Killed with nothing to report it: the plugin also sends session.created
        // when it is reloaded mid-question, so only a new turn ends the wait.
        try created(); try started(); try ask("r1")
        try created()
        XCTAssertEqual(state?.phase, .blocked)
        XCTAssertEqual(state?.requestID, "r1")
        try started()
        XCTAssertEqual(state?.phase, .working)
        XCTAssertNil(state?.requestID)
        try settle("r1", "unknown")
        XCTAssertEqual(state?.phase, .working, "a late answer to the old question")

        // Reported: the row is offline until the session is opened again.
        try ask("r2")
        try send("agent.session.ended", "session.ended")
        XCTAssertEqual(state?.connection, .disconnected)
        XCTAssertNotNil(state?.sessionEndedAtMs)
        try created()
        XCTAssertEqual(state?.connection, .live)
        XCTAssertEqual(state?.confirmation, .confirmed)
        XCTAssertEqual(state?.phase, .unknown)
        XCTAssertNil(state?.requestID)
        XCTAssertNil(state?.sessionEndedAtMs)
        try started()
        XCTAssertEqual(state?.phase, .working)

        // Two requests open at once, settled in either order; the plugin asks
        // again for the one that is left.
        for (first, second) in [("r3", "r4"), ("r4", "r3")] {
            for how in ["resumed", "unknown"] {
                try ask("r3"); try ask("r4")
                try settle(first, how); try ask(second)
                XCTAssertEqual(state?.phase, .blocked)
                XCTAssertEqual(state?.requestID, second)
                try settle(second)
                XCTAssertEqual(state?.phase, .working)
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

    /// A turn end is the panel's own to report.
    func testOnlyThePanelItselfReportsItsTurnEnd() {
        func origin(_ raw: String?, own: Bool) -> TerminalNotificationOrigin? {
            TerminalController.callerOrigin(params: raw.map { ["origin": $0] } ?? [:], callerOwnsPanel: own)
        }
        XCTAssertEqual(origin("turn_end", own: true), .turnEnd)
        XCTAssertNil(origin("turn_end", own: false))
        XCTAssertEqual(origin("needs_you", own: false), .needsYou)
        XCTAssertNil(origin("anything", own: true))
        XCTAssertNil(origin(nil, own: true))
    }

    /// Which panel a caller runs in is read from its connection, never from what the request says.
    @MainActor
    func testACallerIsKnownByItsTerminal() throws {
        let workspace = Workspace()
        let (own, other) = (UUID(), UUID())
        workspace.panelTTYNames = [own: "/dev/null", other: "/dev/zero"]
        let device = UInt32(bitPattern: try XCTUnwrap(TerminalPIDResolver.ttyDevice(for: "/dev/null")))
        func verified(_ panel: UUID, device: UInt32?, claims: UUID? = nil) -> Bool {
            SocketCommandContext.withContext(SocketCommandContext(
                method: "notification.create_for_target", allowsFocus: false, callerPanelId: claims, callerTTYDevice: device)) {
                TerminalController.shared.callerIsVerified(in: panel, of: workspace)
            }
        }
        XCTAssertTrue(verified(own, device: device))
        XCTAssertFalse(verified(other, device: device, claims: other), "it claims a panel it does not run in")
        XCTAssertFalse(verified(own, device: nil, claims: own))
        XCTAssertFalse(TerminalController.shared.callerIsVerified(in: own, of: workspace), "no connection")
    }

    // MARK: Closing

    /// Ghostty takes dsh's prompt row for an idle shell, so c11 asks on its own
    /// evidence, on c11's close and on Ghostty's.
    @MainActor
    func testLiveDshAsksBeforeClosing() throws {
        let workspace = Workspace()
        let panel = try XCTUnwrap(workspace.focusedPanelId)
        let surface = try XCTUnwrap(workspace.terminalPanel(for: panel)).surface
        surface.useExecShellForTesting()
        surface.hasLiveProcessOverrideForTesting = true
        func declare(_ kind: String) throws {
            _ = try PanelMetadataStore.shared.setMetadata(workspaceId: workspace.id, surfaceId: panel,
                partial: ["terminal_type": kind], mode: .merge, source: .explicit)
        }
        func asks() -> [Bool] {
            [workspace.panelNeedsConfirmClose(panelId: panel, fallbackNeedsConfirmClose: false),
             workspace.ghosttyCloseNeedsConfirm(panelId: panel, ghosttyNeedsConfirm: false)]
        }
        try declare("codex")
        XCTAssertEqual(asks(), [false, false], "other agents keep Ghostty's answer")
        XCTAssertTrue(workspace.ghosttyCloseNeedsConfirm(panelId: panel, ghosttyNeedsConfirm: true))
        try declare("dsh")
        XCTAssertEqual(asks(), [true, true])
        workspace.updatePanelShellActivityState(panelId: panel, state: .promptIdle)
        XCTAssertEqual(asks(), [false, false], "dsh ended; the shell is back")
        workspace.updatePanelShellActivityState(panelId: panel, state: .unknown)
        surface.hasLiveProcessOverrideForTesting = false
        XCTAssertEqual(asks(), [false, false], "nothing runs there")

        XCTAssertTrue(Workspace.agentHoldsShellPrompt(ownsTerminal: true, shellActivityState: .promptIdle),
                      "the kernel outranks a stale shell report")
    }
}
