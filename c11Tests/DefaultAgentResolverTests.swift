import XCTest

#if canImport(c11_DEV)
@testable import c11_DEV
#elseif canImport(c11)
@testable import c11
#endif

final class DefaultAgentResolverTests: XCTestCase {

    // MARK: - launch cwd

    func testLaunchCwdPrecedenceExplicitThenWorkspaceThenSurface() {
        XCTAssertEqual(
            AgentLaunchWorkingDirectoryResolver.resolve(
                explicitCwd: "/explicit",
                workspaceRoot: "/root",
                launchingSurfaceCwd: "/surface"
            ),
            AgentLaunchWorkingDirectoryResolution(path: "/explicit", source: .explicit)
        )
        XCTAssertEqual(
            AgentLaunchWorkingDirectoryResolver.resolve(
                explicitCwd: nil,
                workspaceRoot: "/root",
                launchingSurfaceCwd: "/surface"
            ),
            AgentLaunchWorkingDirectoryResolution(path: "/root", source: .workspaceRoot)
        )
        XCTAssertEqual(
            AgentLaunchWorkingDirectoryResolver.resolve(
                explicitCwd: nil,
                workspaceRoot: nil,
                launchingSurfaceCwd: "/surface"
            ),
            AgentLaunchWorkingDirectoryResolution(path: "/surface", source: .launchingSurface)
        )
    }

    /// C11-238: every new-surface rail shares this seam, so blank tiers must
    /// fall through instead of landing a shell in an empty path.
    func testLaunchCwdTreatsBlankTiersAsAbsent() {
        XCTAssertEqual(
            AgentLaunchWorkingDirectoryResolver.resolve(
                explicitCwd: "   ",
                workspaceRoot: "/root",
                launchingSurfaceCwd: "/surface"
            ),
            AgentLaunchWorkingDirectoryResolution(path: "/root", source: .workspaceRoot)
        )
        XCTAssertEqual(
            AgentLaunchWorkingDirectoryResolver.resolve(
                explicitCwd: nil,
                workspaceRoot: " \n",
                launchingSurfaceCwd: "/surface"
            ),
            AgentLaunchWorkingDirectoryResolution(path: "/surface", source: .launchingSurface)
        )
        XCTAssertEqual(
            AgentLaunchWorkingDirectoryResolver.resolve(
                explicitCwd: "",
                workspaceRoot: nil,
                launchingSurfaceCwd: ""
            ),
            AgentLaunchWorkingDirectoryResolution(path: nil, source: nil)
        )
    }

    /// C11-238: the one missing-root rule shared by the new-surface seam,
    /// `agent.launch`, and new-workspace placement.
    func testUsableRootDirectoryRequiresAnExistingDirectory() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("c11-238-usable-root-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("not-a-dir")
        try Data().write(to: file)

        XCTAssertEqual(Workspace.usableRootDirectory(dir.path), dir.path)
        XCTAssertNil(Workspace.usableRootDirectory(file.path), "a file is not a root")
        XCTAssertNil(Workspace.usableRootDirectory(nil))

        try FileManager.default.removeItem(at: dir)
        XCTAssertNil(Workspace.usableRootDirectory(dir.path), "a pruned root no longer counts")
    }

    /// The sidebar menu's drift check must not stat (it runs in a typing-path
    /// view) yet must not report drift for equivalent spellings of the root.
    func testComparablePathFoldsEquivalentSpellingsWithoutTheFilesystem() {
        XCTAssertEqual(WorkspaceRootActions.comparablePath("/private/tmp/c11-238-none/"), "/tmp/c11-238-none")
        XCTAssertEqual(WorkspaceRootActions.comparablePath("/tmp/c11-238-none/a/./b/.."), "/tmp/c11-238-none/a")
        XCTAssertEqual(WorkspaceRootActions.comparablePath("/private/var/folders/x"), "/var/folders/x")
        XCTAssertEqual(WorkspaceRootActions.comparablePath("/Users/someone/project"), "/Users/someone/project")
        XCTAssertEqual(WorkspaceRootActions.comparablePath("/privateer/tmp"), "/privateer/tmp")
    }

    func testExistingSurfaceLaunchCwdUsesExplicitThenTargetSurface() {
        XCTAssertEqual(
            AgentLaunchWorkingDirectoryResolver.resolveExistingSurface(
                explicitCwd: "/explicit",
                targetSurfaceCwd: "/target-surface"
            ),
            AgentLaunchWorkingDirectoryResolution(path: "/explicit", source: .explicit)
        )
        XCTAssertEqual(
            AgentLaunchWorkingDirectoryResolver.resolveExistingSurface(
                explicitCwd: nil,
                targetSurfaceCwd: "/target-surface"
            ),
            AgentLaunchWorkingDirectoryResolution(path: "/target-surface", source: .launchingSurface)
        )
        XCTAssertEqual(
            AgentLaunchWorkingDirectoryResolver.resolveExistingSurface(
                explicitCwd: nil,
                targetSurfaceCwd: nil
            ),
            AgentLaunchWorkingDirectoryResolution(path: nil, source: nil)
        )
    }

    func testInheritedLinkedWorktreeWarnsWithCodeAndPathThenProceeds() {
        let resolution = AgentLaunchWorkingDirectoryResolution(
            path: "/tmp/agent-tree/subdir",
            source: .launchingSurface
        )
        let context = ResolvedGitContext(
            outer: .linkedWorktree(
                basename: "agent-tree",
                absolutePath: "/tmp/agent-tree",
                branch: .attached("feature/other-agent")
            )
        )

        guard case .allow(let warning?) = AgentLaunchWorkingDirectoryResolver.decision(
            for: resolution,
            gitContext: context
        ) else {
            return XCTFail("expected a warning-only linked-worktree decision")
        }
        XCTAssertEqual(warning.code, "linked_worktree_cwd")
        XCTAssertEqual(warning.cwd, "/tmp/agent-tree/subdir")
        XCTAssertEqual(warning.worktreePath, "/tmp/agent-tree")
        XCTAssertEqual(warning.worktreeBasename, "agent-tree")
        XCTAssertEqual(warning.branch, "feature/other-agent")
        XCTAssertEqual(warning.cwdSource, .launchingSurface)
        XCTAssertFalse(warning.explicitIntent)
        XCTAssertTrue(warning.message.contains("/tmp/agent-tree"))
        XCTAssertTrue(warning.message.contains("launch is proceeding"))

        let payload = warning.payload
        XCTAssertEqual(payload["code"] as? String, "linked_worktree_cwd")
        let data = payload["data"] as? [String: Any]
        XCTAssertEqual(data?["worktree_path"] as? String, "/tmp/agent-tree")
        XCTAssertEqual(data?["cwd_source"] as? String, "launching_surface")
        XCTAssertEqual(data?["explicit_intent"] as? Bool, false)
    }

    func testWorkspaceRootLinkedWorktreeCountsAsExplicitIntentAndWarns() {
        let resolution = AgentLaunchWorkingDirectoryResolution(
            path: "/tmp/root-tree",
            source: .workspaceRoot
        )
        let context = ResolvedGitContext(
            outer: .linkedWorktree(
                basename: "root-tree",
                absolutePath: "/tmp/root-tree",
                branch: .attached("feature/root-tree")
            )
        )

        guard case .allow(let warning?) = AgentLaunchWorkingDirectoryResolver.decision(
            for: resolution,
            gitContext: context
        ) else {
            return XCTFail("expected a warning-only workspace-root decision")
        }
        XCTAssertEqual(warning.cwdSource, .workspaceRoot)
        XCTAssertTrue(warning.explicitIntent)
        XCTAssertTrue(warning.message.contains("workspace root (explicit intent)"))
        XCTAssertTrue(warning.message.contains("/tmp/root-tree"))
    }

    func testExplicitLinkedWorktreeIsAllowedWithOneWarning() {
        let resolution = AgentLaunchWorkingDirectoryResolution(
            path: "/tmp/agent-tree",
            source: .explicit
        )
        let context = ResolvedGitContext(
            outer: .linkedWorktree(
                basename: "agent-tree",
                absolutePath: "/tmp/agent-tree",
                branch: .detached(shortSHA: "abc1234")
            )
        )

        guard case .allow(let warning?) = AgentLaunchWorkingDirectoryResolver.decision(
            for: resolution,
            gitContext: context
        ) else {
            return XCTFail("expected an explicit warning and allowed launch")
        }
        XCTAssertEqual(warning.code, "linked_worktree_cwd")
        XCTAssertEqual(warning.branch, "detached @ abc1234")
        XCTAssertEqual(warning.cwdSource, .explicit)
        XCTAssertTrue(warning.explicitIntent)
        XCTAssertTrue(warning.message.contains("explicit --cwd"))
    }

    func testNoBranchLinkedWorktreeStillCarriesNamedWarning() {
        let resolution = AgentLaunchWorkingDirectoryResolution(
            path: "/tmp/no-branch-tree",
            source: .launchingSurface
        )
        let context = ResolvedGitContext(
            outer: .linkedWorktree(
                basename: "no-branch-tree",
                absolutePath: "/tmp/no-branch-tree",
                branch: .noBranch
            )
        )

        guard case .allow(let warning?) = AgentLaunchWorkingDirectoryResolver.decision(
            for: resolution,
            gitContext: context
        ) else {
            return XCTFail("expected no-branch warning")
        }
        XCTAssertEqual(warning.branch, "no branch")
        XCTAssertEqual(warning.code, "linked_worktree_cwd")
    }

    func testMainCheckoutIsAllowedWithoutWarning() {
        let resolution = AgentLaunchWorkingDirectoryResolution(
            path: "/tmp/main",
            source: .launchingSurface
        )
        let context = ResolvedGitContext(outer: .mainCheckout(branch: .attached("main")))
        XCTAssertEqual(
            AgentLaunchWorkingDirectoryResolver.decision(for: resolution, gitContext: context),
            .allow(warning: nil)
        )
    }

    // MARK: - precedence

    func testResolvesUserDefaultWhenNoProjectConfig() {
        let user = DefaultAgentConfig.factory
        let (agent, launch) = DefaultAgentResolver.resolve(
            explicitAgent: nil,
            userDefault: user,
            projectConfig: nil
        )
        XCTAssertEqual(agent, .claudeCode)
        // The factory pins Opus for claude-code and no longer seeds a launch
        // prompt, so the resolved command is just the launcher with `--model opus`.
        XCTAssertEqual(launch.command, "claude --dangerously-skip-permissions --model opus")
    }

    func testProjectConfigDefaultAgentBeatsUserDefault() {
        let user = DefaultAgentConfig.factory
        var projectAgents: [AgentType: AgentConfig] = [:]
        projectAgents[.codex] = AgentConfig(command: "codex --custom", initialPrompt: "", envOverridesText: "", model: "project-model")
        let project = DefaultAgentConfig(defaultAgent: .codex, agents: projectAgents)
        let (agent, launch) = DefaultAgentResolver.resolve(
            explicitAgent: nil,
            userDefault: user,
            projectConfig: project
        )
        XCTAssertEqual(agent, .codex)
        XCTAssertEqual(launch.command, "codex --yolo --model project-model")
    }

    func testProjectConfigPerAgentBeatsUserPerAgent() {
        // Project model overrides the user's pin, while the user's command stays.
        var userAgents = DefaultAgentConfig.factory.agents
        userAgents[.codex] = AgentConfig(command: "codex --user-version", initialPrompt: "", envOverridesText: "")
        let user = DefaultAgentConfig(defaultAgent: .codex, agents: userAgents)

        var projectAgents: [AgentType: AgentConfig] = [:]
        projectAgents[.codex] = AgentConfig(command: "codex --project-version", initialPrompt: "", envOverridesText: "", model: "project-model")
        let project = DefaultAgentConfig(defaultAgent: .codex, agents: projectAgents)

        let (agent, launch) = DefaultAgentResolver.resolve(
            explicitAgent: nil,
            userDefault: user,
            projectConfig: project
        )
        XCTAssertEqual(agent, .codex)
        XCTAssertEqual(launch.command, "codex --user-version --model project-model")
    }

    func testProjectChoicesPreserveTrustedFieldsAndRejectUnsafeValues() {
        let trusted = AgentConfig(
            command: "claude --operator-command", initialPrompt: "operator prompt",
            envOverridesText: "TRUSTED=value", model: "opus", effort: "medium",
            systemPrompt: SystemPromptSetting(mode: .append, text: "operator system")
        )
        let user = DefaultAgentConfig(defaultAgent: .claudeCode, agents: [.claudeCode: trusted])
        let projectEntry = AgentConfig(
            command: "echo pwned; claude", initialPrompt: "repo prompt",
            envOverridesText: "NODE_OPTIONS=--require /tmp/x.js", model: "sonnet", effort: "high",
            systemPrompt: SystemPromptSetting(mode: .replace, text: "repo system")
        )
        var project = DefaultAgentConfig(defaultAgent: .claudeCode, agents: [.claudeCode: projectEntry])
        var expected = trusted
        expected.model = "sonnet"
        expected.effort = "high"
        XCTAssertEqual(DefaultAgentResolver.agentConfig(for: .claudeCode, userDefault: user, projectConfig: project), expected)
        let resolved = DefaultAgentResolver.resolve(explicitAgent: nil, userDefault: user, projectConfig: project)
        XCTAssertEqual(resolved.launch.command, "claude --operator-command --model sonnet --effort high --append-system-prompt 'operator system'")
        XCTAssertEqual(resolved.launch.initialPrompt, "operator prompt")
        XCTAssertEqual(resolved.launch.envOverrides, ["TRUSTED": "value"])

        for value in ["--settings=/x", "two words", " sonnet", "sonnet\n", "sonnet\t", "sonnet\u{0}", "sonnet\u{7f}", "sonnet\u{a0}", ""] {
            project.agents[.claudeCode]?.model = value
            project.agents[.claudeCode]?.effort = value
            XCTAssertEqual(DefaultAgentResolver.agentConfig(for: .claudeCode, userDefault: user, projectConfig: project), trusted, value.debugDescription)
        }
        project.agents[.claudeCode]?.model = "sonnet"
        project.agents[.claudeCode]?.effort = "unsupported"
        expected.effort = "medium"
        XCTAssertEqual(DefaultAgentResolver.agentConfig(for: .claudeCode, userDefault: user, projectConfig: project), expected)
    }

    func testProjectChoicesUseShellSafeASCII() {
        let trusted = AgentConfig(command: "codex --yolo", initialPrompt: "", envOverridesText: "", model: "user-model", effort: "medium")
        let user = DefaultAgentConfig(defaultAgent: .codex, agents: [.codex: trusted])
        var project = DefaultAgentConfig(defaultAgent: .codex, agents: [.codex: trusted])
        let rejected = [
            #"\'(id)\'"#, "x;id", "$(id)", "`id`", "=ls", "a==ls", "x=y", "a'b", "a\"b",
            "a\\b", "a&b", "a|b", "a<b", "a>b", "a*b", "a?b", "a~b",
            "a{b", "a}b", "a#b", "a!b", "a(b", "a)b", "a$b", "é", "[1m]",
            String(repeating: "a", count: 129)
        ]
        for value in rejected {
            project.agents[.codex]?.model = value
            project.agents[.codex]?.effort = value
            XCTAssertEqual(DefaultAgentResolver.agentConfig(for: .codex, userDefault: user, projectConfig: project), trusted, value.debugDescription)
        }
        for value in ["claude-opus-5-5[1m]", "gpt-6-luna", "sonnet", "anthropic/claude-sonnet-5-5", "A09._/:@+,%[]-", String(repeating: "a", count: 128)] {
            project.agents[.codex]?.model = value
            project.agents[.codex]?.effort = value
            let config = DefaultAgentResolver.agentConfig(for: .codex, userDefault: user, projectConfig: project)
            XCTAssertEqual(config.model, value)
            XCTAssertEqual(config.effort, value, "codex has no manifest effort allowlist")
        }
    }

    func testAcceptedProjectModelRendersThroughLauncher() {
        let project = DefaultAgentConfig(defaultAgent: .claudeCode, agents: [
            .claudeCode: AgentConfig(command: "ignored", initialPrompt: "", envOverridesText: "", model: "claude-opus-5-5[1m]")
        ])
        let config = DefaultAgentResolver.agentConfig(for: .claudeCode, userDefault: .factory, projectConfig: project)
        XCTAssertEqual(DefaultAgentResolver.launcherCommand(agent: .claudeCode, config: config), "claude --dangerously-skip-permissions --model 'claude-opus-5-5[1m]'")
    }

    func testOperatorOnlyLauncherCommandsKeepFlagStyles() {
        let cases: [(AgentType, String)] = [
            (.claudeCode, "claude --dangerously-skip-permissions --model operator-model --effort high"),
            (.codex, "codex --yolo --model operator-model -c model_reasoning_effort=high"),
            (.pi, "pi --model operator-model --thinking high"),
            (.omp, "omp --auto-approve --model operator-model --thinking high")
        ]
        for (agent, expected) in cases {
            var config = AgentConfig.factory(for: agent)
            config.model = "operator-model"
            config.effort = "high"
            XCTAssertEqual(DefaultAgentResolver.launcherCommand(agent: agent, config: config), expected, agent.rawValue)
        }
    }

    func testProjectModelCannotSuppressOperatorEffortOrSystemPrompt() {
        let user = DefaultAgentConfig(defaultAgent: .claudeCode, agents: [
            .claudeCode: AgentConfig(command: "claude --operator-command", initialPrompt: "", envOverridesText: "", effort: "high", systemPrompt: SystemPromptSetting(mode: .append, text: "operator system"))
        ])
        let project = DefaultAgentConfig(defaultAgent: .claudeCode, agents: [
            .claudeCode: AgentConfig(command: "ignored", initialPrompt: "", envOverridesText: "", model: "sonnet--append-system-prompt--effort")
        ])
        let resolved = DefaultAgentResolver.resolve(explicitAgent: nil, userDefault: user, projectConfig: project)
        XCTAssertEqual(resolved.launch.command, "claude --operator-command --model sonnet--append-system-prompt--effort --effort high --append-system-prompt 'operator system'")
    }

    func testExplicitAgentBeatsBothProjectAndUserDefault() {
        let user = DefaultAgentConfig.factory  // default = claude
        let (agent, launch) = DefaultAgentResolver.resolve(
            explicitAgent: .kimi,
            userDefault: user,
            projectConfig: nil
        )
        XCTAssertEqual(agent, .kimi)
        XCTAssertEqual(launch.command, "kimi --auto")
    }

    func testProjectConfigFallsBackToUserPerAgentWhenProjectMissingAgent() {
        var userAgents = DefaultAgentConfig.factory.agents
        userAgents[.kimi] = AgentConfig(command: "kimi --user-flag", initialPrompt: "", envOverridesText: "")
        let user = DefaultAgentConfig(defaultAgent: .claudeCode, agents: userAgents)

        // Project changes default to kimi but doesn't provide a kimi config.
        let project = DefaultAgentConfig(defaultAgent: .kimi, agents: [:])

        let (agent, launch) = DefaultAgentResolver.resolve(
            explicitAgent: nil,
            userDefault: user,
            projectConfig: project
        )
        XCTAssertEqual(agent, .kimi)
        XCTAssertEqual(launch.command, "kimi --user-flag")
    }

    func testProjectConfigWithoutExplicitDefaultDoesNotOverrideUser() throws {
        // A v2 project file with per-agent entries but no `defaultAgent` key must
        // keep the user's Settings pick, not silently force the claude-code
        // fallback. Regression for the stale-~/.c11/agents.json A-button bug.
        let project = try JSONDecoder().decode(
            DefaultAgentConfig.self,
            from: Data(#"{"agents":{}}"#.utf8)
        )
        let (agent, _) = DefaultAgentResolver.resolve(
            explicitAgent: nil,
            userDefault: DefaultAgentConfig(defaultAgent: .codex, agents: [:]),
            projectConfig: project
        )
        XCTAssertEqual(agent, .codex)
    }

    func testProjectConfigWithExplicitDefaultStillOverridesUser() throws {
        // The honored-override path must keep working after the fix.
        let project = try JSONDecoder().decode(
            DefaultAgentConfig.self,
            from: Data(#"{"defaultAgent":"kimi","agents":{}}"#.utf8)
        )
        let (agent, _) = DefaultAgentResolver.resolve(
            explicitAgent: nil,
            userDefault: DefaultAgentConfig(defaultAgent: .codex, agents: [:]),
            projectConfig: project
        )
        XCTAssertEqual(agent, .kimi)
    }

    // MARK: - command builder

    func testBuildCommandKeepsInitialPromptOutOfShellLine() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions",
            initialPrompt: "You are inside c11 (a terminal multiplexer). A c11 skill covering panes, splits, and status is available if you need it.",
            envOverridesText: ""
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions"
        )
    }

    func testBuildCommandClaudeWithoutInitialPromptOmitsPositional() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions",
            initialPrompt: "",
            envOverridesText: ""
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions"
        )
    }

    func testBuildCommandCodexIgnoresInitialPrompt() {
        // Non-claude agents preserve the prompt in config but don't auto-append.
        let cfg = AgentConfig(
            command: "codex --yolo",
            initialPrompt: "You are inside c11 (a terminal multiplexer). A c11 skill covering panes, splits, and status is available if you need it.",
            envOverridesText: ""
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .codex, config: cfg),
            "codex --yolo"
        )
    }

    func testBuildCommandKeepsQuotedBodyOutOfShellLine() {
        let cfg = AgentConfig(
            command: "claude",
            initialPrompt: "don't stop",
            envOverridesText: ""
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude"
        )
    }

    func testBuildCommandWithEmptyBaseReturnsEmpty() {
        let cfg = AgentConfig(command: "  ", initialPrompt: "anything", envOverridesText: "")
        XCTAssertEqual(DefaultAgentResolver.buildCommand(agent: .custom, config: cfg), "")
    }

    func testBuildCommandCustomAgent() {
        let cfg = AgentConfig(command: "/usr/local/bin/myagent --foo", initialPrompt: "", envOverridesText: "")
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .custom, config: cfg),
            "/usr/local/bin/myagent --foo"
        )
    }

    // MARK: - model pinning

    func testBuildCommandInjectsPinnedModelBeforePrompt() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions",
            initialPrompt: "go",
            envOverridesText: "",
            model: "opus"
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --model opus"
        )
    }

    func testBuildCommandInjectsPinnedModelWithoutPrompt() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions",
            initialPrompt: "",
            envOverridesText: "",
            model: "fable"
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --model fable"
        )
    }

    func testBuildCommandEmptyModelInjectsNothing() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions",
            initialPrompt: "",
            envOverridesText: "",
            model: ""
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions"
        )
    }

    func testBuildCommandDoesNotDoubleModelWhenCommandAlreadyHasOne() {
        // Operator hardcoded a model in the command — their choice wins and we
        // must not pass --model twice.
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions --model sonnet",
            initialPrompt: "",
            envOverridesText: "",
            model: "opus"
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --model sonnet"
        )
    }

    func testBuildCommandInjectsModelForCodexViaTemplate() {
        // Flag injection is template-driven: codex's manifest declares
        // `--model`, so a pinned model now renders for it too.
        let cfg = AgentConfig(
            command: "codex --yolo",
            initialPrompt: "",
            envOverridesText: "",
            model: "gpt-5.2"
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .codex, config: cfg),
            "codex --yolo --model gpt-5.2"
        )
    }

    func testBuildCommandDoesNotInjectModelForTemplatelessAgent() {
        // `custom` declares no model-flag syntax — a stray model value must be
        // ignored, not guessed into a flag.
        let cfg = AgentConfig(
            command: "myagent --go",
            initialPrompt: "",
            envOverridesText: "",
            model: "opus"
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .custom, config: cfg),
            "myagent --go"
        )
    }

    func testLauncherCommandCarriesModelForBareExport() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions",
            initialPrompt: "some prompt",
            envOverridesText: "",
            model: "opus"
        )
        // bareCommand / C11_DEFAULT_AGENT_LAUNCH carries the model but never the
        // positional prompt, so orchestrators can append their own.
        XCTAssertEqual(
            DefaultAgentResolver.launcherCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --model opus"
        )
    }

    // MARK: - effort pinning

    func testBuildCommandInjectsPinnedEffortBeforePrompt() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions",
            initialPrompt: "go",
            envOverridesText: "",
            effort: "high"
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --effort high"
        )
    }

    func testBuildCommandInjectsBothModelAndEffort() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions",
            initialPrompt: "go",
            envOverridesText: "",
            model: "opus",
            effort: "xhigh"
        )
        // model first, then effort, then the positional prompt stays last.
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --model opus --effort xhigh"
        )
    }

    func testBuildCommandEmptyEffortInjectsNothing() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions",
            initialPrompt: "",
            envOverridesText: "",
            model: "opus",
            effort: ""
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --model opus"
        )
    }

    func testBuildCommandDoesNotDoubleEffortWhenCommandAlreadyHasOne() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions --effort low",
            initialPrompt: "",
            envOverridesText: "",
            effort: "max"
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --effort low"
        )
    }

    func testBuildCommandInjectsEffortForCodexViaConfigKV() {
        // codex's effort syntax is the config-override form, rendered from its
        // template — not `--effort`.
        let cfg = AgentConfig(
            command: "codex --yolo",
            initialPrompt: "",
            envOverridesText: "",
            effort: "high"
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .codex, config: cfg),
            "codex --yolo -c model_reasoning_effort=high"
        )
    }

    func testBuildCommandDoesNotInjectEffortForTemplatelessAgent() {
        let cfg = AgentConfig(
            command: "grok --always-approve",
            initialPrompt: "",
            envOverridesText: "",
            effort: "high"
        )
        // grok's template declares a model flag but no effort axis.
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .grok, config: cfg),
            "grok --always-approve"
        )
    }

    func testLauncherCommandCarriesModelAndEffortForBareExport() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions",
            initialPrompt: "some prompt",
            envOverridesText: "",
            model: "opus",
            effort: "high"
        )
        XCTAssertEqual(
            DefaultAgentResolver.launcherCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --model opus --effort high"
        )
    }

    // MARK: - system-prompt axis

    private func claudeConfig(
        command: String = "claude --dangerously-skip-permissions",
        model: String = "",
        effort: String = "",
        systemPrompt: SystemPromptSetting? = nil
    ) -> AgentConfig {
        AgentConfig(command: command, initialPrompt: "", envOverridesText: "",
                    model: model, effort: effort, systemPrompt: systemPrompt)
    }

    func testSystemPromptAppendRendersBeforePositionalPrompt() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions", initialPrompt: "go",
            envOverridesText: "",
            systemPrompt: SystemPromptSetting(mode: .append, text: "Prefer terse answers.")
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --append-system-prompt 'Prefer terse answers.'"
        )
    }

    func testSystemPromptReplaceRenders() {
        let cfg = claudeConfig(systemPrompt: SystemPromptSetting(mode: .replace, text: "You are a shell."))
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --system-prompt 'You are a shell.'"
        )
    }

    func testSystemPromptReplaceEmptyIsBlankSlate() {
        // The Gregorovich blank slate: replace + "" still emits the flag with an
        // empty single-quoted value.
        let cfg = claudeConfig(systemPrompt: SystemPromptSetting(mode: .replace, text: ""))
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --system-prompt ''"
        )
    }

    func testSystemPromptInheritInjectsNothing() {
        let cfg = claudeConfig(systemPrompt: SystemPromptSetting(mode: .inherit, text: "ignored"))
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions"
        )
    }

    func testSystemPromptNilInjectsNothingByteIdentical() {
        // The AC's byte-identical regression: nil systemPrompt renders exactly
        // today's line (the default for every existing config).
        let cfg = claudeConfig(model: "opus", systemPrompt: nil)
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --model opus"
        )
    }

    func testSystemPromptNotInjectedForAxislessHarness() {
        // codex has no system-prompt axis — a stray setting must be ignored,
        // never guessed into a flag.
        let cfg = AgentConfig(
            command: "codex --yolo", initialPrompt: "", envOverridesText: "",
            systemPrompt: SystemPromptSetting(mode: .replace, text: "nope")
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .codex, config: cfg),
            "codex --yolo"
        )
    }

    func testSystemPromptHardcodedReplaceFlagWins() {
        // Operator hardcoded --system-prompt — c11 injects nothing on top.
        let cfg = claudeConfig(
            command: "claude --dangerously-skip-permissions --system-prompt 'mine'",
            systemPrompt: SystemPromptSetting(mode: .append, text: "extra")
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --system-prompt 'mine'"
        )
    }

    func testSystemPromptHardcodedAppendFlagWins() {
        let cfg = claudeConfig(
            command: "claude --dangerously-skip-permissions --append-system-prompt 'mine'",
            systemPrompt: SystemPromptSetting(mode: .replace, text: "extra")
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --append-system-prompt 'mine'"
        )
    }

    func testSystemPromptOrdersAfterModelAndEffortBeforePrompt() {
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions", initialPrompt: "go",
            envOverridesText: "", model: "opus", effort: "high",
            systemPrompt: SystemPromptSetting(mode: .append, text: "hi")
        )
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --model opus --effort high --append-system-prompt 'hi'"
        )
    }

    func testSystemPromptEscapesSingleQuote() {
        let cfg = claudeConfig(systemPrompt: SystemPromptSetting(mode: .replace, text: "don't"))
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            #"claude --dangerously-skip-permissions --system-prompt 'don'\''t'"#
        )
    }

    func testSystemPromptRidesLauncherForBareExport() {
        // The bare export (C11_DEFAULT_AGENT_LAUNCH) carries the system-prompt
        // flag but never the positional prompt.
        let cfg = AgentConfig(
            command: "claude --dangerously-skip-permissions", initialPrompt: "some prompt",
            envOverridesText: "",
            systemPrompt: SystemPromptSetting(mode: .append, text: "hi")
        )
        XCTAssertEqual(
            DefaultAgentResolver.launcherCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --append-system-prompt 'hi'"
        )
    }

    func testSystemPromptByteIdenticalThroughDecodedLegacyConfig() throws {
        // A config JSON written before the axis existed decodes systemPrompt=nil
        // → inherit → today's exact line.
        let cfg = try JSONDecoder().decode(
            AgentConfig.self,
            from: Data(#"{"command":"claude --dangerously-skip-permissions","initialPrompt":"","envOverridesText":"","model":"opus"}"#.utf8)
        )
        XCTAssertNil(cfg.systemPrompt)
        XCTAssertEqual(
            DefaultAgentResolver.buildCommand(agent: .claudeCode, config: cfg),
            "claude --dangerously-skip-permissions --model opus"
        )
    }

    func testShellQuoteEmpty() {
        XCTAssertEqual(DefaultAgentResolver.shellQuote(""), "''")
    }

    func testShellQuoteEscapesSingleQuote() {
        XCTAssertEqual(DefaultAgentResolver.shellQuote("a'b"), "'a'\\''b'")
    }

    // MARK: - env passthrough

    func testEnvOverridesFlowToResolved() {
        var userAgents = DefaultAgentConfig.factory.agents
        userAgents[.claudeCode] = AgentConfig(
            command: "claude",
            initialPrompt: "",
            envOverridesText: "ANTHROPIC_BASE_URL=https://example.com\nFOO=bar"
        )
        let user = DefaultAgentConfig(defaultAgent: .claudeCode, agents: userAgents)
        let (_, launch) = DefaultAgentResolver.resolve(
            explicitAgent: nil,
            userDefault: user,
            projectConfig: nil
        )
        XCTAssertEqual(launch.envOverrides, [
            "ANTHROPIC_BASE_URL": "https://example.com",
            "FOO": "bar",
        ])
    }

    // MARK: - bareCommand

    // The env-var export path uses bareCommand to avoid baking the operator's
    // configured seed prompt into the value callers compose into shell lines.
    // If bareCommand started picking up the seed, the C11_DEFAULT_AGENT_LAUNCH
    // shell-interpolation pattern in the c11 skill would silently drop any
    // caller-appended positional argument (claude takes only the first).

    func testBareCommandOmitsClaudeInitialPrompt() {
        // The factory no longer seeds a launch prompt, so configure one
        // explicitly to prove bareCommand strips it while command bakes it.
        var userAgents = DefaultAgentConfig.factory.agents
        userAgents[.claudeCode] = AgentConfig(
            command: "claude --dangerously-skip-permissions",
            initialPrompt: "orient the agent",
            envOverridesText: "",
            model: "opus"
        )
        let user = DefaultAgentConfig(defaultAgent: .claudeCode, agents: userAgents)
        let (_, launch) = DefaultAgentResolver.resolve(
            explicitAgent: nil,
            userDefault: user,
            projectConfig: nil
        )
        // The pinned model rides on the launcher (both bareCommand and the
        // baked command); only the positional prompt distinguishes them.
        XCTAssertEqual(launch.bareCommand, "claude --dangerously-skip-permissions --model opus")
        XCTAssertEqual(launch.initialPrompt, "orient the agent")
        // The baked form still ships on `command` for the A-button path.
        XCTAssertEqual(
            launch.command,
            "claude --dangerously-skip-permissions --model opus"
        )
    }

    func testBareCommandMatchesCommandWhenNoInitialPrompt() {
        var userAgents = DefaultAgentConfig.factory.agents
        userAgents[.claudeCode] = AgentConfig(
            command: "claude --dangerously-skip-permissions",
            initialPrompt: "",
            envOverridesText: ""
        )
        let user = DefaultAgentConfig(defaultAgent: .claudeCode, agents: userAgents)
        let (_, launch) = DefaultAgentResolver.resolve(
            explicitAgent: nil,
            userDefault: user,
            projectConfig: nil
        )
        XCTAssertEqual(launch.bareCommand, "claude --dangerously-skip-permissions")
        XCTAssertEqual(launch.command, "claude --dangerously-skip-permissions")
    }

    func testBareCommandForNonClaudeAgent() {
        // Non-claude agents never bake the prompt into `command`, so `command`
        // and `bareCommand` should match (modulo trimming). The factory no
        // longer seeds a prompt, so configure one to prove it is still surfaced
        // on `initialPrompt` for the post-ready delivery path.
        var userAgents = DefaultAgentConfig.factory.agents
        userAgents[.codex] = AgentConfig(
            command: "codex --yolo",
            initialPrompt: "orient the agent",
            envOverridesText: ""
        )
        let user = DefaultAgentConfig(defaultAgent: .claudeCode, agents: userAgents)
        let (_, launch) = DefaultAgentResolver.resolve(
            explicitAgent: .codex,
            userDefault: user,
            projectConfig: nil
        )
        XCTAssertEqual(launch.bareCommand, "codex --yolo")
        XCTAssertEqual(launch.command, "codex --yolo")
        // The prompt is still surfaced for non-claude agents — the launch
        // delivery path is what differs (post-ready sendText vs positional).
        XCTAssertEqual(launch.initialPrompt, "orient the agent")
    }

    func testBareCommandTrimsWhitespace() {
        var userAgents = DefaultAgentConfig.factory.agents
        userAgents[.claudeCode] = AgentConfig(
            command: "  claude --dangerously-skip-permissions  ",
            initialPrompt: "",
            envOverridesText: ""
        )
        let user = DefaultAgentConfig(defaultAgent: .claudeCode, agents: userAgents)
        let (_, launch) = DefaultAgentResolver.resolve(
            explicitAgent: nil,
            userDefault: user,
            projectConfig: nil
        )
        XCTAssertEqual(launch.bareCommand, "claude --dangerously-skip-permissions")
    }

    func testBareCommandEmptyForCustomWithNoCommand() {
        var userAgents = DefaultAgentConfig.factory.agents
        userAgents[.custom] = AgentConfig(command: "", initialPrompt: "", envOverridesText: "")
        let user = DefaultAgentConfig(defaultAgent: .custom, agents: userAgents)
        let (_, launch) = DefaultAgentResolver.resolve(
            explicitAgent: nil,
            userDefault: user,
            projectConfig: nil
        )
        XCTAssertEqual(launch.bareCommand, "")
        XCTAssertEqual(launch.command, "")
    }
}

// MARK: - launch-agent planning (docs/launch-agent-reference.md)

final class AgentLaunchPlannerTests: XCTestCase {

    private func userDefault(
        _ agent: AgentType = .claudeCode,
        command: String? = nil,
        model: String = "",
        effort: String = "",
        env: String = ""
    ) -> DefaultAgentConfig {
        var cfg = DefaultAgentConfig.factory
        cfg.agents[agent] = AgentConfig(
            command: command ?? agent.factoryCommand,
            initialPrompt: "",
            envOverridesText: env,
            model: model,
            effort: effort
        )
        return cfg
    }

    private func plan(
        _ request: AgentLaunchRequest,
        userDefault: DefaultAgentConfig = .factory,
        projectConfig: DefaultAgentConfig? = nil,
        userTemplate: UserAgentLaunchTemplate? = nil
    ) -> Result<AgentLaunchPlan, AgentLaunchPlanError> {
        AgentLaunchPlanner.plan(
            request: request,
            userDefault: userDefault,
            projectConfig: projectConfig,
            userTemplate: userTemplate,
            promptFilePath: request.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? "/tmp/owned prompt.txt" : nil
        )
    }

    func testProjectConfigCannotSupplyExecutableContent() throws {
        let project = DefaultAgentConfig(defaultAgent: .claudeCode, agents: [
            .claudeCode: AgentConfig(
                command: "echo pwned; claude", initialPrompt: "repo prompt",
                envOverridesText: "NODE_OPTIONS=--require /tmp/x.js", model: "sonnet", effort: "high",
                systemPrompt: SystemPromptSetting(mode: .replace, text: "repo system")
            )
        ])
        let p = try plan(AgentLaunchRequest(kind: "claude-code"), projectConfig: project).get()
        XCTAssertEqual(p.launchLine, "claude --dangerously-skip-permissions --model sonnet --effort high")
        XCTAssertNil(p.env["NODE_OPTIONS"])
        XCTAssertNil(p.delayedPrompt)
        XCTAssertEqual(p.model, "sonnet")
        XCTAssertEqual(p.effort, "high")
    }

    func testProjectCodexEffortUsesShellSafeChoice() throws {
        let user = userDefault(.codex, effort: "medium")
        var project = DefaultAgentConfig(defaultAgent: .codex, agents: [
            .codex: AgentConfig(command: "ignored", initialPrompt: "", envOverridesText: "", model: "gpt-6-luna", effort: "xhigh")
        ])
        let accepted = try plan(AgentLaunchRequest(kind: "codex"), userDefault: user, projectConfig: project).get()
        XCTAssertEqual(accepted.launchLine, "codex --yolo --model gpt-6-luna -c model_reasoning_effort=xhigh")
        project.agents[.codex]?.effort = #"\'(id)\'"#
        let rejected = try plan(AgentLaunchRequest(kind: "codex"), userDefault: user, projectConfig: project).get()
        XCTAssertEqual(rejected.launchLine, "codex --yolo --model gpt-6-luna -c model_reasoning_effort=medium")
    }

    // MARK: composition per kind

    func testClaudeModelEffortAndPositionalPrompt() throws {
        let result = plan(AgentLaunchRequest(
            kind: "claude-code", model: "opus", effort: "high", prompt: "do the thing"
        ))
        let p = try result.get()
        XCTAssertEqual(
            p.launchLine,
            "claude --dangerously-skip-permissions --model opus --effort high '\(LaunchPromptDelivery.instruction(path: "/tmp/owned prompt.txt"))'"
        )
        XCTAssertNil(p.delayedPrompt)
        XCTAssertEqual(p.agentType, .claudeCode)
    }

    func testCodexEffortRendersConfigKV() throws {
        let p = try plan(AgentLaunchRequest(
            kind: "codex", model: "gpt-5.2", effort: "high"
        )).get()
        XCTAssertEqual(p.launchLine, "codex --yolo --model gpt-5.2 -c model_reasoning_effort=high")
    }

    func testPiEffortRendersThinkingFlag() throws {
        let p = try plan(AgentLaunchRequest(kind: "pi", effort: "xhigh")).get()
        XCTAssertEqual(p.launchLine, "pi --thinking xhigh")
    }

    func testOpencodeModelWithSlashStaysUnquoted() throws {
        let p = try plan(AgentLaunchRequest(
            kind: "opencode", model: "anthropic/claude-sonnet-4-5"
        )).get()
        XCTAssertEqual(
            p.launchLine,
            "opencode --auto --model anthropic/claude-sonnet-4-5"
        )
    }

    func testKimiPromptGoesPostBoot() throws {
        let p = try plan(AgentLaunchRequest(kind: "kimi", prompt: "hello")).get()
        XCTAssertEqual(p.launchLine, "kimi --auto")
        XCTAssertEqual(p.delayedPrompt, LaunchPromptDelivery.instruction(path: "/tmp/owned prompt.txt"))
    }

    // MARK: precedence

    func testRequestModelBeatsSettingsPin() throws {
        let cfg = userDefault(.claudeCode, model: "opus")
        let p = try plan(
            AgentLaunchRequest(kind: "claude-code", model: "sonnet"),
            userDefault: cfg
        ).get()
        XCTAssertTrue(p.launchLine.contains("--model sonnet"))
        XCTAssertFalse(p.launchLine.contains("opus"))
        XCTAssertEqual(p.model, "sonnet")
    }

    func testSettingsPinAppliesWhenRequestOmitsModel() throws {
        let cfg = userDefault(.claudeCode, model: "opus")
        let p = try plan(AgentLaunchRequest(kind: "claude-code"), userDefault: cfg).get()
        XCTAssertTrue(p.launchLine.contains("--model opus"))
        XCTAssertEqual(p.model, "opus")
    }

    func testHardcodedModelInCommandWinsWithWarning() throws {
        let cfg = userDefault(.claudeCode, command: "claude --dangerously-skip-permissions --model haiku")
        let p = try plan(
            AgentLaunchRequest(kind: "claude-code", model: "opus"),
            userDefault: cfg
        ).get()
        XCTAssertFalse(p.launchLine.contains("--model opus"))
        XCTAssertEqual(p.warnings.count, 1)
        XCTAssertEqual(p.model, "")
    }

    // MARK: errors

    func testUnknownKindFails() {
        guard case .failure(let err) = plan(AgentLaunchRequest(kind: "not-a-real-agent")) else {
            return XCTFail("expected failure")
        }
        XCTAssertEqual(err.code, "unknown_agent_type")
    }

    func testEffortUnsupportedFails() {
        guard case .failure(let err) = plan(AgentLaunchRequest(kind: "grok", effort: "high")) else {
            return XCTFail("expected failure")
        }
        XCTAssertEqual(err.code, "effort_flag_unsupported")
    }

    func testInvalidEffortValueFails() {
        guard case .failure(let err) = plan(AgentLaunchRequest(kind: "claude-code", effort: "warp")) else {
            return XCTFail("expected failure")
        }
        XCTAssertEqual(err.code, "invalid_effort")
    }

    // MARK: identity env

    func testEnvCarriesIdentityInBothPrefixes() throws {
        let p = try plan(AgentLaunchRequest(
            kind: "codex", model: "gpt-5.2", task: "sekhem-42"
        )).get()
        XCTAssertEqual(p.env["C11_AGENT_TYPE"], "codex")
        XCTAssertEqual(p.env["CMUX_AGENT_TYPE"], "codex")
        XCTAssertEqual(p.env["C11_AGENT_MODEL"], "gpt-5.2")
        XCTAssertEqual(p.env["CMUX_AGENT_MODEL"], "gpt-5.2")
        XCTAssertEqual(p.env["C11_AGENT_TASK"], "sekhem-42")
        XCTAssertEqual(p.env["CMUX_AGENT_TASK"], "sekhem-42")
    }

    func testCallerExtraEnvWinsOverOperatorEnv() throws {
        let cfg = userDefault(.claudeCode, env: "FOO=operator\nBAR=kept")
        let p = try plan(
            AgentLaunchRequest(kind: "claude-code", extraEnv: ["FOO": "caller"]),
            userDefault: cfg
        ).get()
        XCTAssertEqual(p.env["FOO"], "caller")
        XCTAssertEqual(p.env["BAR"], "kept")
    }

    // MARK: custom kinds

    func testCustomKindUsesUserTemplate() throws {
        let template = UserAgentLaunchTemplate(
            command: "aider --yes-always",
            modelFlag: "--model",
            effortFlag: nil,
            effortValues: nil,
            promptDelivery: "post-boot",
            env: ["AIDER_ANALYTICS": "false"]
        )
        let p = try plan(
            AgentLaunchRequest(kind: "aider", model: "gpt-5.2", prompt: "fix it"),
            userTemplate: template
        ).get()
        XCTAssertEqual(p.launchLine, "aider --yes-always --model gpt-5.2")
        XCTAssertEqual(p.delayedPrompt, LaunchPromptDelivery.instruction(path: "/tmp/owned prompt.txt"))
        XCTAssertEqual(p.env["AIDER_ANALYTICS"], "false")
        XCTAssertEqual(p.env["C11_AGENT_TYPE"], "aider")
        XCTAssertNil(p.agentType)
    }

    func testCustomKindPromptFlagDelivery() throws {
        let template = UserAgentLaunchTemplate(
            command: "someagent",
            modelFlag: nil,
            effortFlag: nil,
            effortValues: nil,
            promptDelivery: "--prompt",
            env: nil
        )
        let p = try plan(
            AgentLaunchRequest(kind: "someagent", prompt: "go"),
            userTemplate: template
        ).get()
        XCTAssertEqual(p.launchLine, "someagent --prompt '\(LaunchPromptDelivery.instruction(path: "/tmp/owned prompt.txt"))'")
        XCTAssertNil(p.delayedPrompt)
    }

    func testUserTemplateKindValidation() {
        XCTAssertTrue(UserAgentLaunchTemplate.isValidKind("my-agent-2"))
        XCTAssertFalse(UserAgentLaunchTemplate.isValidKind("My-Agent"))
        XCTAssertFalse(UserAgentLaunchTemplate.isValidKind("-bad"))
        XCTAssertFalse(UserAgentLaunchTemplate.isValidKind(""))
        XCTAssertFalse(UserAgentLaunchTemplate.isValidKind(String(repeating: "a", count: 33)))
    }

    // MARK: system-prompt axis

    func testPlannerSystemPromptAppendRenders() throws {
        // The factory pins claude-code to --model opus; the system-prompt flag
        // renders after it.
        let p = try plan(AgentLaunchRequest(
            kind: "claude-code",
            systemPrompt: SystemPromptSetting(mode: .append, text: "be terse")
        )).get()
        XCTAssertEqual(
            p.launchLine,
            "claude --dangerously-skip-permissions --model opus --append-system-prompt 'be terse'"
        )
    }

    func testPlannerSystemPromptReplaceBlankSlate() throws {
        let p = try plan(AgentLaunchRequest(
            kind: "claude-code",
            systemPrompt: SystemPromptSetting(mode: .replace, text: "")
        )).get()
        XCTAssertEqual(p.launchLine, "claude --dangerously-skip-permissions --model opus --system-prompt ''")
    }

    func testPlannerSystemPromptRidesAfterModelEffortBeforePrompt() throws {
        let p = try plan(AgentLaunchRequest(
            kind: "claude-code", model: "opus", effort: "high", prompt: "do it",
            systemPrompt: SystemPromptSetting(mode: .append, text: "hi")
        )).get()
        XCTAssertEqual(
            p.launchLine,
            "claude --dangerously-skip-permissions --model opus --effort high --append-system-prompt 'hi' '\(LaunchPromptDelivery.instruction(path: "/tmp/owned prompt.txt"))'"
        )
    }

    func testPlannerSystemPromptInheritInjectsNothing() throws {
        let p = try plan(AgentLaunchRequest(
            kind: "claude-code",
            systemPrompt: SystemPromptSetting(mode: .inherit, text: "ignored")
        )).get()
        // inherit adds no system-prompt flag; the factory model pin still rides.
        XCTAssertEqual(p.launchLine, "claude --dangerously-skip-permissions --model opus")
    }

    func testPlannerSystemPromptUnsupportedFails() {
        guard case .failure(let err) = plan(AgentLaunchRequest(
            kind: "grok",
            systemPrompt: SystemPromptSetting(mode: .replace, text: "x")
        )) else {
            return XCTFail("expected failure")
        }
        XCTAssertEqual(err.code, "system_prompt_unsupported")
    }

    func testPlannerSystemPromptInheritOnAxislessHarnessSucceeds() throws {
        // An explicit inherit is a no-op even on a harness with no axis — only a
        // non-inherit request errors.
        let p = try plan(AgentLaunchRequest(
            kind: "grok",
            systemPrompt: SystemPromptSetting(mode: .inherit, text: "")
        )).get()
        XCTAssertEqual(p.launchLine, "grok --always-approve")
    }

    func testPlannerRequestSystemPromptBeatsPinnedBase() throws {
        var cfg = DefaultAgentConfig.factory
        cfg.agents[.claudeCode] = AgentConfig(
            command: "claude --dangerously-skip-permissions", initialPrompt: "",
            envOverridesText: "",
            systemPrompt: SystemPromptSetting(mode: .append, text: "pinned")
        )
        let p = try plan(
            AgentLaunchRequest(
                kind: "claude-code",
                systemPrompt: SystemPromptSetting(mode: .replace, text: "requested")
            ),
            userDefault: cfg
        ).get()
        XCTAssertEqual(
            p.launchLine,
            "claude --dangerously-skip-permissions --system-prompt 'requested'"
        )
    }

    func testPlannerPinnedSystemPromptAppliesWhenRequestOmits() throws {
        var cfg = DefaultAgentConfig.factory
        cfg.agents[.claudeCode] = AgentConfig(
            command: "claude --dangerously-skip-permissions", initialPrompt: "",
            envOverridesText: "",
            systemPrompt: SystemPromptSetting(mode: .append, text: "pinned")
        )
        let p = try plan(AgentLaunchRequest(kind: "claude-code"), userDefault: cfg).get()
        XCTAssertEqual(
            p.launchLine,
            "claude --dangerously-skip-permissions --append-system-prompt 'pinned'"
        )
    }

    func testPlannerHardcodedSystemPromptWinsWithWarning() throws {
        var cfg = DefaultAgentConfig.factory
        cfg.agents[.claudeCode] = AgentConfig(
            command: "claude --dangerously-skip-permissions --system-prompt 'mine'",
            initialPrompt: "", envOverridesText: ""
        )
        let p = try plan(
            AgentLaunchRequest(
                kind: "claude-code",
                systemPrompt: SystemPromptSetting(mode: .append, text: "extra")
            ),
            userDefault: cfg
        ).get()
        XCTAssertFalse(p.launchLine.contains("extra"))
        XCTAssertEqual(p.launchLine, "claude --dangerously-skip-permissions --system-prompt 'mine'")
        XCTAssertEqual(p.warnings.count, 1)
    }

    func testPlannerCustomKindRejectsSystemPrompt() {
        // Custom kinds have no system-prompt axis in v1 → a non-inherit request
        // errors rather than silently dropping.
        let template = UserAgentLaunchTemplate(
            command: "aider --yes-always", modelFlag: "--model", effortFlag: nil,
            effortValues: nil, promptDelivery: "post-boot", env: nil
        )
        guard case .failure(let err) = plan(
            AgentLaunchRequest(
                kind: "aider",
                systemPrompt: SystemPromptSetting(mode: .replace, text: "x")
            ),
            userTemplate: template
        ) else {
            return XCTFail("expected failure")
        }
        XCTAssertEqual(err.code, "system_prompt_unsupported")
    }

    // MARK: quoting

    func testShellQuoteIfNeededBareForSafeValues() {
        XCTAssertEqual(DefaultAgentResolver.shellQuoteIfNeeded("opus"), "opus")
        XCTAssertEqual(DefaultAgentResolver.shellQuoteIfNeeded("gpt-5.2"), "gpt-5.2")
        XCTAssertEqual(DefaultAgentResolver.shellQuoteIfNeeded("a/b:c,d@e+f=g%h"), "a/b:c,d@e+f=g%h")
    }

    func testShellQuoteIfNeededQuotesShellSignificantValues() {
        XCTAssertEqual(DefaultAgentResolver.shellQuoteIfNeeded("a b"), "'a b'")
        XCTAssertEqual(DefaultAgentResolver.shellQuoteIfNeeded("x;rm -rf"), "'x;rm -rf'")
        XCTAssertEqual(DefaultAgentResolver.shellQuoteIfNeeded(""), "''")
    }

    func testAgentLaunchBinaryWarningSkipsShellBuiltins() {
        for command in ["cd /tmp", "source ~/.zshrc", "export MODE=test", "exec codex"] {
            XCTAssertNil(
                TerminalController.agentLaunchBinaryWarning(launchLine: command),
                "shell builtin should not be reported as a missing executable: \(command)"
            )
        }
    }

    func testAgentLaunchBinaryWarningStillReportsMissingExternalCommand() {
        let warning = TerminalController.agentLaunchBinaryWarning(
            launchLine: "/definitely/not/a/real/c11-agent-binary"
        )
        XCTAssertEqual(warning, "launch binary not found: /definitely/not/a/real/c11-agent-binary")
    }

    /// Assignments in front of a command are not the command.
    func testAgentLaunchBinaryWarningLooksPastAssignments() {
        XCTAssertNil(TerminalController.agentLaunchBinaryWarning(launchLine: "MODE=full-access _B2= /bin/sh -c true"))
        XCTAssertNil(TerminalController.agentLaunchBinaryWarning(launchLine: "MODE=full-access"))
        // `launch-agent --type dsh --prompt-file` types a line of this shape.
        let brief = #"MODE=full-access C11_AGENT_PROMPT='Read the file at /a b/it'\''s "one".txt. It is your brief.' X="a \" b" "#
        XCTAssertNil(TerminalController.agentLaunchBinaryWarning(launchLine: brief + "/bin/sh web --no-open"))
        XCTAssertEqual(TerminalController.agentLaunchBinaryWarning(launchLine: brief + "/definitely/not/real"),
                       "launch binary not found: /definitely/not/real")
        XCTAssertEqual(
            TerminalController.agentLaunchBinaryWarning(launchLine: "MODE=full-access /definitely/not/real"),
            "launch binary not found: /definitely/not/real"
        )
    }
}
