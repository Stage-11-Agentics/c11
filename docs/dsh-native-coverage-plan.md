# DeepSeek Harness (dsh) in c11: native coverage plan

Status: approved. T0, the spike, is done; T1, T2 and T3 are built (section 3 is what T1 and T2 built). T3 is native mail (`docs/c11-mailbox-guide.md`), dsh on another machine (`docs/c11-relay.md`), dsh rows in `c11 usage`, the lane (`docs/c11-dsh-lane.md`) and `dsh-live` (`docs/c11-guest-agents.md`).

Read against c11 main `ede3fd20258` and dsh 0.3.0-rc.4 (source at `9e7a0955`). dsh facts come from reading its source. The ones the design rests on were then run against a real dsh with a throwaway plugin: first on a real install, then in a sandbox guest with a tagged c11 build. Section 7 lists what both runs proved and what they changed. What is still unproven is listed at the end of the T0 result in section 7. A fresh-context review checked 22 of the claims against both trees; its corrections are folded in.

## 1. Recommendation

Run one `dsh web` server per agent panel, in the panel's terminal, and make that terminal a real agent terminal with a small plugin that c11 bundles and the wrapper loads by dsh's own `--patch` flag. The plugin does two jobs:

1. **It reports to c11**: session id, working and idle, approval pending, model, cache use.
2. **It gives the terminal a prompt line** (the **console** below), so the operator, `c11 send` and the mailbox doorbell type to a dsh agent exactly as they do to Claude Code or Codex.

dsh's own web UI opens on demand in a c11 browser panel beside the terminal (the **companion** below). It is the rich view: diffs, plan review, approvals, model picker.

Of the four shapes compared in section 2: the plugin (d) is the mechanism, the web UI (a) is the rich view on demand, the console is a deliberately small piece of (b), and ACP (c) is rejected for now.

Why this shape:

- Everything c11 gives an agent hangs off a terminal panel with a foreground process and a readable screen: send guards, the doorbell, Waiting and Done, `read-screen`, resume, the interactive-PID check for mail. A dsh agent with only a browser page gets none of it, and each would need a dsh-only replacement.
- c11 owns both ends of the console, so the screen c11 reads is one c11 drew. No other harness gives that.
- If dsh's web UI changes or breaks, the agent still works from the terminal.

What it costs: c11 maintains about a thousand lines of plain JavaScript, with tests, against a plugin API that dsh says will break. The console also goes one step past the wrapper exception as it stood, which needed a ruling (section 5).

T0 is done, and the shape held. On a real dsh the plugin loads, sees the session's events, creates, reopens, prompts and cancels sessions, owns the terminal, reads the port and sign-in URL, and survives eight servers on one dsh home and a patch file changing under it. One corner of the prompt line, a resize under a long draft, needed another design; section 3, step 5 has it.

## 2. The four shapes

| Shape | The operator sees | Verdict |
|---|---|---|
| (a) `dsh web` in a terminal, UI in a linked browser panel, nothing else | A server log, and a web page | Not alone. Kept as the companion. |
| (b) A terminal UI | A TUI in the panel | Third-party TUIs supported, not shipped. The console is the minimal c11-owned version. |
| (c) c11 as an ACP client | A chat view c11 would have to build | No, for dsh at this release. |
| (d) A c11 plugin loaded per launch by `--patch` | Nothing by itself | Yes: the mechanism under everything. |

**(a) alone fails on the terminal.** The terminal runs a server whose stdin nobody reads, so `c11 send` and the typed doorbell report delivery and reach no agent. Waiting and Done read the screen for an idle composer and the latest reply (`Sources/WaitingCheckJudge.swift`), and a server log has neither. The page cannot signal attention either: its title never changes for attention and it uses no notification API (dsh `packages/client/ui-layout/src/client/DocumentTitle.tsx`). There is no URL for one session: the current session is a local-storage key (dsh `packages/client/ui-workspace/src/client/navigation.ts`). And c11's agent-linked companion browsers are mostly unbuilt: only the foundation is on main, off by default (`Sources/AgentCompanionContext.swift`). That plan also draws a cover over any linked browser whose agent was not the last one focused, which is wrong for a primary UI.

**(b) has no official candidate.** dsh ships no terminal UI: the profiles are `web`, `headless`, `acp`, `sdk`, `sdk-preset`, `sdk-minimal`, `cua-mcp` (dsh `packages/util/official-bundles/src/bundles.ts`). Two third-party TUIs exist on npm: `dsh-tui` (a personal project, last published 2026-08) and `@dsh-cc/tui` (active, Claude Code style). Either is the operator's own install into a dsh profile, running third-party code in the process that holds their credentials. c11 should neither ship nor require one. It should not get in the way: the wrapper loads the plugin only for the `web` profile, so `dsh --profile tui` runs as it does outside c11. A full TUI written by c11 would be a product of its own; the console is one prompt line redrawn under the output, as any REPL with background output does.

**(c) cannot give full coverage.** dsh's ACP server calls itself automation-only: whole committed blocks instead of a token stream, no `session/load` (it has list and resume), no questions, plans or modes, and usage reduced to context occupancy (dsh `packages/acp/acp/README.md`). c11 has no chat renderer and no host for an agent without a terminal; its only ACP code is the Grok mail sidecar, which sends `initialize` and `session/prompt` (`CLI/ClaudeMailboxCommand.swift`). A general ACP panel is a product decision larger than dsh (section 9).

**(d) is the one clean injection point.** `--patch <file>` takes a YAML patch list, is repeatable, applies after the profile and home layers, and may insert a plugin by a path relative to the patch file (dsh `apps/cli/reference/README.md`, "Profile boot"; `packages/boot/app-boot/src/index.ts`, `anchorInsertedPluginNames`). The patch is read into memory; no write of it to the dsh home was found. An in-process plugin sees every session, agent and model event.

## 3. How it works

The line c11 types for a new dsh agent:

```sh
C11_DSH_PERMISSION_MODE=danger-full-access dsh web --no-open --port 0
```

1. **Wrapper** (`Resources/bin/dsh`, modelled on `Resources/bin/omp`). It acts only inside a c11 terminal, on a TTY, when the binary it found is DeepSeek Harness (the name `dsh` also belongs to an unrelated distributed-shell tool) and the invocation boots the `web` profile. It then copies the patch and plugin from the bundle into c11's per-user runtime directory for this launch, inserts `--patch <that copy>` directly after the profile token (launcher flags must precede app arguments), claims a placeholder conversation, declares `terminal_type=dsh`, exports the interactive PID and execs, with dsh's standard error sent to a file in that runtime directory (step 5 says why). A small watcher prints that file if dsh ends before the console came up, so a boot failure is not hidden. Everything else passes through untouched: `dsh plugin`, `--version`, `--dump-*`, bare help, every other profile (`headless`, `acp`, `sdk*`, `cua-mcp`, and any with its own terminal UI), a dsh started from a dsh agent's own shell, and anything outside c11. The copy matters because the `web` profile watches its patch files and reloads on change, and a server outlives the c11 build that started it.
2. **Patch and plugin** (`dsh-c11.patch.yml`, four lines, inserts `./dsh-c11.mjs` under an explicit `id:`). The id is required: dsh tears a row without one down and applies it again right after start and on every later change to a patch file. The plugin imports nothing from dsh and declares no dsh version range, since a mismatched range makes dsh disable it (dsh `packages/boot/app-boot/src/plugin-compatibility.ts`). It requires only the session controller, takes the web server through `ctx.inject` so that it still loads where there is none, and registers its listeners as global ones (`{ global: true }`), which is what lets a plugin mounted at the root receive the bound session's events. dsh treats an uncaught error anywhere in the process as fatal, so every handler, timer and stream callback is wrapped: a failure prints one line and leaves dsh running bare. It reads `C11_DSH_SESSION` and `C11_AGENT_PROMPT` once and removes them from the process environment, so a dsh that the agent starts from its own shell cannot inherit this panel's session or brief.
3. **One bound session per panel.** At boot the plugin creates a session in the working directory through the web session controller, the path the UI uses, so it gets the web preset with its tools and skills. On resume it reopens the session named by `C11_DSH_SESSION` with the controller's `resolveAgent`, which answers with the agent or with an error and does not throw. Calling `create` with that id is wrong: once the session has turns, `create` silently returns a different, new session. A session with no events leaves nothing on disk, so an unused one costs nothing. A requested model is selected on that session's own agent; the controller's `selectModel` would also save it as the operator's default, which is their configuration. c11's marks, sends and mail concern the bound session only. If the operator starts another session in that server's web UI, c11 shows the panel idle while it works; the console prints one line saying so.
4. **Reports**, all for the bound session's root agent:

   | dsh signal | c11 call |
   |---|---|
   | session created, after its first durable event | `conversation push --kind dsh --source hook`, with the session directory in the payload |
   | `agent/status` running, idle | `agent-hook working`, `agent-hook idle` |
   | `turn/end` | turn-end notification, so Waiting and Done run |
   | `approval/asked` still undecided after a short delay; `user-questions/request` | journal: blocked on approval or question, observe-only |
   | `approval/decided`, answer | journal: resolved |
   | model selection change | the chip's `model_label` (c11's `model` key takes no `/` or `.`) |
   | each model request's usage | `agent.prompt_cache.report` (counts, provider, model; never text) |

   Seen on a real dsh: an `assistant/message` event carries the reply in `data.message.content`, the token counts in `data.usage`, and a copy of the stream, so the plugin reads the first and ignores the last. A turn's end reason is `data.reason.kind`. Replies arrive as committed messages, not token by token.

5. **Console.** One prompt line at the bottom of the terminal. To keep it intact the plugin takes over the process's terminal output: dsh's own lines are printed above the prompt, and the prompt is redrawn with any half-typed text. A typed line is queued to the bound session. The console prints committed assistant text and one line per tool call, handles bracketed paste so a multi-line `c11 send` is one message, and treats Ctrl-C as cancel while a turn runs (at idle, a second Ctrl-C exits). The prompt and reply markers are drawn in a shape c11's readers are taught to recognise (`Sources/Feed/PromptInputClassifier.swift`, `Sources/WaitingCheckJudge.swift`), reusing the Claude or Codex shape where its rules fit; reader and console are tested against the same fixtures. Commands are `/web`, `/url` and `/cancel`, none of which gives an agent anything: `/web` opens a page no agent can read or drive (typed again it loads the page again, so an answer half written there is lost), and `/url` prints the address without the token. The console never answers an approval or a question: it prints one line and points to dsh's web page.

   Proven on a real dsh: stdin had no dsh listener, raw mode delivered typed text, bracketed paste and Ctrl-C intact, and every byte dsh printed reached the terminal through the plugin's hook (568,768 bytes compared, including a 5,000-line burst, a tool run and a worker thread), with a typed draft intact afterwards.

   Two limits came out of the same runs. A child process that inherits the terminal writes past the hook; in dsh that is a stdio MCP server, which the MCP client starts with its error stream inherited. Sending dsh's standard error to a file at launch fixes it: the child's text lands in the file, and dsh's own error text still reaches the console through the hook. And c11's terminal rewraps the prompt line before the plugin hears about a resize, so a draft wider than a narrowed panel cannot be redrawn safely afterwards: of three redraw rules tried, two lost an output line and the third, which never moves the cursor up, lost nothing but left prompt fragments and joined lines. With an empty draft nothing wraps and nothing went wrong. So the console does three things. It draws only as much of a draft as cannot wrap: a draft that does not fit is shown as the number of hidden characters and its tail (`…24…mailbox recv --ack`), which lets c11 still compare it with what it typed. It marks the prompt row with the standard shell prompt mark (OSC 133), and Ghostty clears a marked row before it rewraps the screen. And it never moves the cursor up.

   dsh prints its sign-in URL, token included, on the terminal at every boot, even with `--no-open` (dsh `packages/bundle/web-app/src/index.ts`). Since the console already mediates output, it withholds that line (proven: the token never reached the terminal in any run) and prints the port instead. Nothing the operator or an agent types prints the token: `/web` hands it to c11 on standard input, and `/url` prints the bare address. Any process running as the operator can read dsh's signing secret from the dsh home anyway, so this is hygiene for screens, saved scrollback and linked machines, not a security boundary.
6. **Companion.** `/web` opens a c11 browser panel anchored to the agent panel and signs it in with dsh's own sign-in URL, so dsh sets its cookie with the attributes and expiry it wants and prunes stale ones itself. Handing over a ready-made cookie was considered and dropped: `c11 browser cookies set` cannot set `HttpOnly` or `SameSite` (`Sources/SocketHandlers/BrowserQueryHandlers.swift`). c11 must not keep the tokened URL. Run in a guest, it mostly does not: dsh answers the sign-in URL with a redirect, so the panel's address, c11's tree, its browser history and its session snapshot hold only the bare server address. The token was found in two places: one line of a Debug build's debug log, which a release build does not write, and the argument list of the `c11` command for the moment it runs. So the plugin runs `c11 browser open --operator-only --url-stdin`: the URL arrives on stdin, and c11 shows, saves and logs it without its query. `--local-storage` puts the bound session's id where dsh's page looks for the session to show, before the page loads, and once, so a reload keeps the session the operator has since picked.

   c11 owns the companion, not the plugin. There is one per agent panel, and its owner is the panel the request came from, by the hc core's own proof of the caller's terminal, so another agent cannot re-point it. The owner is saved with the session. No browser command reads or acts on the page, so no agent can click an approval in it; an agent can still list, move, rename or close the panel, and sees its bare address and title. The page loads nothing from its own host on another port (a content rule list, in place before the first load), because cookies ignore the port and an agent can put its own server's address in a reply; a link to another server opens in an ordinary panel. One limit remains: a command dsh's own agent runs comes from the same terminal as the plugin's, so c11 cannot tell them apart. It can point its own page at another server, load any address of dsh's own server in it, set the page's local storage, or close it; it cannot read it or answer in it; its sign-in stays behind when the server changes. Its sign-in has a WebKit store of its own, per agent panel and per server, given up when the panel closes or moves to another server. In a browser profile any agent's panel on the same address would have been signed in as well, and because cookies ignore the port, in one store for all companions any agent's own little server would have been sent every sign-in. In a `c11 ssh` workspace the companion still loads from this Mac, never through that machine's proxy. It closes when the agent panel closes, however dsh ended. The plugin re-points it when a new server starts (`--if-open`, which never opens one) and closes it when dsh stops in order (`--close`, while dsh is still there to vouch for the command). After a crash or a kill it stays open, so that the resumed server can take it over; until then it shows a page whose server is gone.

## 4. Coverage matrix

"c11 today" is what Claude Code, Codex, Pi and omp get. dsh paths are relative to the dsh repository. Ticket numbers refer to section 7.

| # | Capability | c11 today | What dsh offers | Gap | Work |
|---|---|---|---|---|---|
| 1 | Picker, Default Agent, `launch-agent --type` | `AgentType` in `Sources/DefaultAgentConfig.swift`; manifest in `Sources/AgentManifest.swift`; planner in `Sources/DefaultAgentResolver.swift`; CLI mirror in `Sources/ConfigCommandCore.swift` | Profiles boot as `dsh <profile>`. Web has no model flag; the model is chosen per session (`packages/bundle/web-app/src/startup.ts`, `packages/api/session-controller/src/index.ts`) | A custom JSON kind launches today but is not an agent to c11: no picker, detection, resume, mail or send confirmation | T1: enum case, manifest, mirror. `--model provider/model` rides the launch env (`C11_DSH_MODEL`) and the plugin selects it on the bound session only |
| 2 | Icon and chip | `Sources/AgentChip.swift`; manifest `iconAsset`, `sfSymbolFallback` | None | None | T1: SF symbol, as Pi and omp have. |
| 3 | Model detection | Transcript parsers per kind in `Sources/AgentModelDetection.swift`; `set-agent --model`, which outranks detection | Model selection in session events and on each step (`packages/core/agent/src/runtime-types.ts`) | No parser, and none needed | T1: plugin sets `model_label` at bind and on change |
| 4 | Process detection | `Sources/AgentDetector.swift` (process name, node arguments); per-kind node entry points in `Sources/AgentStartupProbe.swift` | Runs as `node …/lib/bin.js <profile>`; sets no process title (`apps/cli/package.json`) | `dsh` is also another tool's name | T1: detect on the package path, add a startup-probe case; the wrapper's declared type outranks detection (`Sources/PanelMetadataStore.swift`) |
| 5 | Auto-approve | `AgentAutoApprove.byKind` in `Sources/AgentManifest.swift`, pinned by `c11Tests/AgentManifestTests.swift` | Env `DSH_PERMISSION_MODE=danger-full-access` (c11's lines name it as `C11_DSH_PERMISSION_MODE`, which the wrapper applies only when the operator set no mode): sandbox off, approvals never asked. No flag on web. A stored session keeps its own preset (`packages/bundle/base/cordis.patch.yml`). The agent can still ask the operator a question | The table appends flags; dsh needs an env prefix | T1: env-prefix form in the table and in every resume command. Posture: section 5 |
| 6 | Skills install | `Sources/SkillInstaller.swift`, `Sources/AgentSkillsView.swift`, `scripts/sync-installed-skills.sh` | Reads `SKILL.md` folders from the dsh home's `skills` (default `~/.dsh/skills`), `~/.agents/skills`, and the project's `.dsh/skills`, `.agents/skills`; not `~/.claude/skills` (`packages/skill/skill-filesystem/src/index.ts`) | None in format | T1: target `dsh` at `~/.dsh/skills`, consent-sheet toggle, sync-script root |
| 7 | c11 guide note at launch | `Resources/bin/c11-agent-note.sh`, by each harness's own flag | No system-prompt flag on web. A plugin can add a prompt section (`packages/core/system-prompt/src/index.ts`); the `minimal` preset drops added sections | No flag carries text | T1: plugin adds the section from `c11-agent-note.txt`, honours `C11_AGENT_NOTE_DISABLED`. |
| 8 | Session capture | Wrapper `conversation claim`; hook or extension `conversation push` (`CLI/CMUXCLI+Conversation.swift`) | `agent/created` carries the session id (`session-<uuid>` on web). The session directory exists only after the first event (`packages/session/session-persistence-jsonl/src/format.ts`) | None | T1: wrapper claims; plugin pushes id and directory after the first durable event, as omp's wrapper does |
| 9 | Exact resume | One strategy per kind in `Sources/Conversation/Strategies/`, registered in `StrategyRegistry.swift`. After a crash the engine needs a verified transcript (`Sources/CLIResolutionSnapshot.swift`) | Web has no resume flag and no session URL. The controller reopens any stored session | No command-line resume | T1: `DshStrategy` (template: `Strategies/Grok.swift`) types `cd <cwd> && C11_DSH_SESSION='<id>' <launch line>`; plugin reopens it; `transcriptExists` stats the pushed directory |
| 10 | Restart | Terminals survive a c11 restart in the hc core, c11's terminal-holding helper process; `Sources/AgentRestartRegistry.swift`; `Sources/Conversation/HCConversationRecovery.swift` | The server is an ordinary process. A turn cut off by a kill is closed as `interrupted` on reopen, not continued (`packages/session/session-persistence/README.md`) | None | Row 9 covers it. Companion re-point: T2 |
| 11 | Lifecycle | `c11 agent-hook working|idle` (`CLI/CMUXCLI+ClaudeHook.swift`); journal adapters are a closed list (`Sources/Journal/JournalEvent.swift`) | `agent/status`, `turn/start`, `turn/end` with a reason, `agent/error` (`packages/core/agent/src/runtime-types.ts`, `packages/core/session/src/types.ts`) | No journal adapter for dsh | T1: plugin sends the edges; new adapter `dsh_plugin` with session, turn, blocked and error, modelled on `opencode_plugin` |
| 12 | Attention: Waiting, Done, `Needs you:` | A turn-end notification, then a screen read that needs an idle composer and a reply marker; Claude and Codex only (`Sources/WaitingCheckJudge.swift`) | Nothing on the page | A server log has no composer | T1: console draws both; `dsh` joins the kinds whose replies that reader parses; plugin posts the turn-end notification |
| 13 | Permission prompts | Observe-only: Claude's `PermissionRequest` becomes a journal approval (`Sources/Journal/ClaudeHookMapping.swift`) | `approval/asked`, `approval/decided`, `user-questions/request`; a pending request waits for the next web client (`packages/interaction/user-approval/src/index.ts`, `packages/api/gateway/src/index.ts`) | `asked` is logged even when policy rejects at once | T1: report blocked only when still undecided after a short delay. Never answer. The operator answers in the companion (T2) |
| 14 | Mailbox | Typed doorbell needs a composer reader per kind (`Sources/Feed/PromptInputClassifier.swift`). Native routes are a closed list (`Sources/Mailbox/MailboxNativeDoorbell.swift`, `Resources/bin/mailbox-native.mjs`) | A prompt to an idle session starts a turn (`packages/api/session-controller/src/index.ts`) | No reader, no route: today c11 queues mail for a dsh panel and says it cannot ring it. Reading it from the agent's shell works | T1: typed doorbell through the console. T3: native route `dsh_plugin` |
| 15 | Prompt cache and usage | `agent.prompt_cache.report` (`Sources/PromptCacheReports.swift`; senders `Resources/bin/omp-prompt-cache.ts`, `pi-lifecycle.ts`). `c11 usage` parses Claude and Codex transcripts only | Per request: input, output, cache-read and cache-write tokens, provider, model (`packages/llm/llm/src/types.ts`) | No cache lifetime reported; `c11 usage` has no dsh reader | T1: plugin reports each request. T3: dsh rows in `c11 usage` |
| 16 | `c11 send` | Guard and submit confirmation read the composer (`Sources/Feed/SendInputGuard.swift`) | None | Server stdin goes nowhere | T1: console; the working edge confirms the submit |
| 17 | Prompt files | Body staged to a file; a one-line "Read the file at …" goes positional, by flag, or typed after boot (`Sources/LaunchPromptStore.swift`, `Sources/LaunchPromptDelivery.swift`) | `dsh web` accepts no prompt argument | A positional would be rejected | T1: new delivery form, a one-shot `C11_AGENT_PROMPT='…'` prefix on the launch line; plugin submits it as the first message. Typing after boot works meanwhile |
| 18 | Remote machines | `launch-agent --on`; the relay kit ships the Claude wrapper and a generated Codex shim, no others (`docs/c11-relay.md`). `--on` forwards no ports; `c11 ssh` workspaces proxy loopback HTTP (`Sources/Panels/BrowserPanel.swift`) | Skips opening a browser under SSH | Wrapper and plugin are not in the kit; no companion over `--on` | T3: kit ships wrapper, patch and plugin. Console works over `--on`; companion only in `c11 ssh` workspaces |
| 19 | Sandbox guests | Kinds in `scripts/sandbox-agent.sh`, with provider fixtures such as `scripts/fixtures/pi-mailbox-provider.ts` | A keyless mock model route (`packages/experimental/llm-mock`), which the installed CLI does not include and which cannot call tools | No dsh kind. c11's guest images have no Node that dsh accepts | T1: kind `dsh` with its own Node and a scripted mock model loaded by `--patch`, no key. T3: `dsh-live` |
| 20 | Localization | `agentType.<case>` in `Resources/Localizable.xcstrings`; `scripts/check-localization-catalog.py` | Its own eight UI locales | None | T1: `agentType.dsh` and any new strings in six locales. Console lines are English, like every wrapper's output |
| 21 | Docs and skill pages | Kind lists in `skills/c11/references/` (api, metadata, conversation, mailbox, orchestration), `docs/launch-agent-reference.md`, `docs/adding-a-new-agent.md`, the wrapper list in `AGENTS.md`, CLI help | None | None | T1: update each, add a dsh section (posture, `/web`, privacy defaults), sync the installed skills |

## 5. The tenant-config rule

**Inside the rule as written:**

- The wrapper is on PATH only in c11 terminals, writes only to c11's own runtime directory, and falls through outside c11.
- The plugin loads into one process by dsh's own launch flag. dsh initialises its own profile directory at boot, as it does outside c11.
- Reports carry ids, states and token counts, never text.
- Skills go to `~/.dsh/skills` only through the existing consent sheet.
- The sign-in token stays in the dsh process and in transit to the companion. c11 keeps it out of metadata, snapshots, history and logs.
- c11 sets nothing about dsh telemetry. Upstream defaults stay the operator's choice: the `web` profile sends no product analytics and session telemetry waits for explicit feedback, but with DeepSeek's official API the session log is attached to model requests (dsh `packages/session/session-log-deepseek/src/index.ts`; the telemetry environment switches do not turn that one off). The dsh skill page states this in one factual line.
- c11 does not enable dsh's cross-session messaging tool or create a profile, and it changes one existing dsh row, `storage-json`, only for a server started with `--port 0` (section 5, item 4).

**Ruled on, because each goes past the rule as it was written:**

1. **The console.** Today's exception lets a wrapper load a bundled plugin to observe and to deliver the mail doorbell. A plugin that reads the terminal, prints the agent's replies and mediates the process's terminal output is new: c11 supplying a harness's input surface. It writes no tenant config. It submits whatever is typed into that terminal, by the operator or by `c11 send`, which is the same trust line every terminal harness has. It also applies when the operator types `dsh web` by hand in a c11 terminal: the port and browser hand-off stay as typed, and the terminal gains the prompt (`C11_DSH_CONSOLE_DISABLED=1` turns it off). The sentence in `AGENTS.md`: *"The dsh wrapper may load a bundled plugin by `--patch` that gives a `dsh web` process a line prompt in its own terminal: it submits typed lines to the one session bound to that panel, prints that session's committed output, and withholds the sign-in token from the screen. It answers no approval or question, stores nothing, and stays off for any profile that has its own terminal UI."* Approved.
2. **The note by plugin.** The exception says the note travels "by that harness's own flag". dsh has no flag that carries text; the flag is `--patch` and the plugin adds a prompt section. OpenCode's per-launch runtime config is the precedent. Approved.
3. **The default posture.** dsh's only no-approval mode also turns its sandbox off. Approved: c11 starts dsh agents in `danger-full-access`.
4. **The scheduler.** On a shared dsh home a scheduled task fires once per running server (section 6). Decided: the scheduler stays on, and a server started with `--port 0`, as c11 starts them, keeps what dsh stores per server in a folder of its own. The wrapper names that folder by the session id, under c11's runtime folder, so it follows the session through close and resume; one patch row points dsh's `storage-json` at it. In a test with eight servers, two tasks started 2 conversations with separate folders and 15 with one shared folder. The scheduled tasks, the web page's workspace list, the session projection cache and the computer-use permission file are then per session; sessions and credentials stay shared. A server on a fixed port keeps dsh's shared folder, since only one can hold the port.

## 6. Ports and server lifecycle

- **One server per agent panel.** The process is the agent, which is what c11's PID checks, close semantics and terminal persistence assume. A shared server would make one crash take every dsh agent, would need c11 to supervise a daemon, and would have every companion fight over one local-storage key for the current session.
- **Ports.** `--port 0`: the OS assigns one and the plugin reads it in-process from the web server service (proven). The sign-in URL is available in-process too, once dsh has finished loading; asked for earlier it comes back empty. A c11-launched server never takes the default 3080, so a `dsh web` the operator runs themselves keeps it. A taken port is fatal to dsh (exit 1, no fallback), which is the reason not to pick ports ourselves. The per-workspace `CMUX_PORT` range is no use here: several agents share a workspace.
- **Auth in the companion.** The token is random per process and memory-only. dsh exchanges it for a 30-day cookie named after a hash of host and port, signed with a secret kept in the dsh home (dsh `packages/host/authentication-token/src/browser-auth.ts`). The per-port name and per-origin local storage mean many servers can share one WebKit store. A companion does not use that: its store is its own (section 3, step 6). Every restart is a new port and so a new cookie; dsh removes stale ones at sign-in, which is one reason to sign in through its own URL.
- **Many servers, one dsh home.** Each session has a kernel write lease, so two servers cannot write one session (dsh `packages/session/session-persistence-jsonl/src/lease.ts`). The JSON store for web state (workspace list, schedules) has no cross-process lock: last write wins, and a scheduled task may fire once per server (dsh `packages/storage/storage-json/README.md`). dsh tolerates a second process on a home (its desktop app and CLI share one) but does not design for eight. T0 ran eight for ten minutes, 2,220 prompts: none failed, every shared file valid, 130 to 290 MB of memory per server and no sustained growth. The one defect is the predicted one: a task that starts a new session, created in the first server, fired in all eight, leaving eight sessions for one task. A patch row that disables dsh's scheduler removes it: dsh starts cleanly and the model is no longer offered the schedule tools. T1 leaves the scheduler on (section 5).
- **c11 quits, restarts or updates.** The terminal lives on in the hc core, so the server, its port and its token are unchanged. Lifecycle reports fail quietly while c11 is away and resume at the next edge. The companion panel restores its URL and its cookie still signs in. An update replaces the app bundle under running servers; they are unaffected because each loaded its patch and plugin from a per-launch copy.
- **The server process dies** (reboot, kill, panel recreated). c11's resume types the launch line with `C11_DSH_SESSION`. New process, new port, new token: the plugin reopens the session and re-points the companion c11 has open for the panel. dsh closes the cut-off turn as interrupted.
- **Panel closed.** c11 hangs up the terminal. dsh handles only interrupt and terminate (dsh `apps/cli/src/profile-boot.ts`), and Node's default for a hangup is to die at once with no cleanup. c11 closes the companion itself, because it owns it. To let dsh clean up, the plugin must catch the hangup, and a handler that catches it must pass dsh a terminate itself. On a real install a handler that did not forward left dsh running: it was still up 44 seconds later, until killed. One that did forward saw the plugin's cleanup run and dsh exit 0 within a tenth of a second. So the rule is: no hangup handler without the forward, and T1 checks that closing a panel leaves no dsh process. In a guest, closing a c11 panel that ran dsh with the forward left no process 3 seconds later, and the plugin's cleanup had run. c11 delivers the hangup twice. The plugin should forward only the first; in that run it forwarded both and dsh still exited cleanly.
- **Agent shells.** dsh strips the caller's `DSH_*` names, and any name containing KEY, TOKEN, SECRET or PASSWORD, from the shells its tools run (dsh `packages/subprocess/subprocess/src/index.ts`), then sets its own, among them `DSH_SESSION_ID` and `DSH_WEB_URL` (the server's address, without the token). In a guest all 51 of a c11 panel's own variables reached the tool shell, and `c11 identify` there named the dsh panel as the caller. `C11_SOCKET_PASSWORD` would not survive, so with a socket password the CLI must find it in settings (not run). `DSH_PERMISSION_MODE` is not passed on: a dsh the agent starts itself runs in dsh's default mode.
- **Mail needs full access.** With `danger-full-access` the agent's shell sends and reads c11 mail. Under dsh's default sandbox the socket commands still work, but `c11 mailbox send` fails, because the sandbox refuses the CLI's write into c11's own mail folder, and `c11 mailbox recv --ack` exits 0 and prints nothing while the mail stays unread. The second is also a c11 defect: the CLI should say why it returned nothing.

## 7. Build order

Four steps. T0, the spike that decided whether T1 is built as written, is done: the shape survived, and T1 and T2 below are amended by what it found. T2 and T3 are independent of each other once T1 is merged.

### Proven on a real install, 2026-12-21

A throwaway plugin, loaded by `--patch` into `dsh web --no-open --port 0` on a pseudo-terminal, with an isolated dsh home and a hosted model. Not a guest and not the mock route.

| Check | Result |
|---|---|
| A `--patch` plugin outside the install and the dsh home, importing nothing from dsh, loads in the `web` profile | Pass |
| Mounted at the root, it receives `agent/status` and session events for a session made through the session controller | Pass, with listeners registered as global |
| Create a session, queue a prompt, cancel a running turn, all in-process | Pass. The cancel ended the turn in about 50 ms |
| Reopen a session in a new process | Pass with `resolveAgent`: same id, and a prompt ran on the old history. **Correction 1:** `create` with the id returned a new session |
| The terminal is free: typed text, bracketed paste, Ctrl-C, resize | Pass. No dsh stdin listener. Prompt redraw under heavy output not tried |
| Withhold the sign-in line from the terminal | Pass, by rewriting it in the output hook. Reading the port and URL in-process not tried |
| A hangup handler in the plugin | **Correction 2:** it must forward a terminate, or dsh never exits. With the forward, cleanup ran and dsh exited 0 |

Both corrections are folded into sections 3 and 6.

### T0 result: proven in a sandbox guest, 2026-12-21 and 22

One guest for half an hour. dsh 0.3.0-rc.4 with Node 26.15.1, the same install tree as the run above. No provider key: the model was a scripted stand-in loaded by `--patch`, which can call dsh's shell tool. dsh's own process ran behind a guard that refuses every connection except to the guest itself; wherever its list was saved, the eight-server run included, dsh had attempted none. Items 3 and 6, the resize half of item 1, and the resume and close checks ran inside a tagged c11 build of main.

| # | Check | Result |
|---|---|---|
| 1 | One prompt line under heavy output | Pass. Every byte dsh printed went through the hook; 5,000 burst lines in order; a typed draft intact |
| 1 | Nothing writes past the hook | One leak: a child that inherits the terminal, in practice a stdio MCP server's error stream. Fixed by sending dsh's standard error to a file at launch |
| 1 | The prompt line across a resize, in c11's terminal | Pass with an empty draft: 380 of 380 lines intact through two narrow and wide cycles. **Fail** with a draft wider than the narrowed panel: every redraw rule tried lost a line or left fragments; the one that never moves the cursor up lost nothing |
| 2 | Port and sign-in URL read in-process | Pass. The URL must be asked for after dsh has finished loading |
| 3 | `c11` from the agent's shell, full access | Pass: identify, mail send, mail read. All of a panel's c11 variables arrive |
| 3 | The same under dsh's default sandbox | Socket commands pass. `mailbox send` fails and `mailbox recv --ack` silently returns nothing |
| 3 | A dsh started from that shell sees neither the session id nor the brief | Pass. In `headless` the plugin does not load at all and dsh prints a warning, so the wrapper's pass-through is required |
| 4 | Eight servers, one dsh home, ten minutes | 2,220 prompts, no failure, shared files valid, 130 to 290 MB each. **One scheduled task fired eight times** |
| 5 | Patch file touched, edited, broken, deleted, replaced | Safe: dsh keeps running in every case. A changed `config` restarts the plugin, which reopens its session. A row without `id:` is re-applied after start and on every change |
| 6 | The sign-in URL signs a c11 browser panel in | Pass. c11 keeps the token only in a Debug build's debug log and, briefly, in a command's arguments. The page does not show the bound session |
| also | Resume in a c11 panel, brief by environment, panel close | Same session five times; the brief ran and was gone from the agent's shell; closing the panel left no dsh process |

Closed after the run: the guest's c11 accepts any local caller on its socket, while an ordinary c11 accepts only callers that descend from it. The missing case was run on a real dsh in c11 2.0.6 with the default socket setting: `c11 identify` from the agent's shell exited 0 and named the dsh panel as the caller, under both permission modes.

Not proven: the MCP leak was shown with a stand-in child and by reading the installed MCP client, not with a real MCP server.

### T1: dsh is a c11 agent: kind, wrapper, bundled plugin with console, exact resume

> Add DeepSeek Harness as agent kind `dsh` (display name "DeepSeek Harness"), following `docs/dsh-native-coverage-plan.md` sections 3 and 4.
>
> Bundle: `Resources/bin/dsh` (wrapper), `dsh-c11.patch.yml`, `dsh-c11.mjs` (reports and console), each added to the Copy CLI phase; new wrapper exports added to `AgentWrapperEnvironmentKey` and the launch scrub list.
>
> Rules T0 set: every patch row has an explicit `id:`; the wrapper sends dsh's standard error to a file in c11's runtime directory; the plugin takes the web server by `ctx.inject`, asks for the sign-in URL only after dsh has finished loading, reads replies from `data.message.content`, forwards a hangup once, restores the terminal on exit, never moves the cursor up, draws only as much of a draft as cannot wrap, and marks its prompt row so the terminal clears it before a rewrap.
>
> App: `AgentType` case and manifest; env-prefix forms for auto-approve and for prompt delivery; model carried in the launch env; detector strings and startup-probe case; the console's prompt and reply markers recognised by the composer reader and the `Needs you:` reader; `DshStrategy` and its registry entry; journal adapter `dsh_plugin`; skills target and consent-sheet toggle; `ConfigCommandCore` mirror; `agentType.dsh` in six locales.
>
> Scripts and docs: `sandbox-agent.sh` kind `dsh`, which stages a Node new enough for dsh and a scripted mock model loaded by `--patch` (dsh's own mock route is not in the installed CLI and cannot call tools); `sync-installed-skills.sh` root; every kind list in matrix row 21; the wrapper paragraph in `AGENTS.md` as ruled; the dsh skill page says that c11 mail needs full access.
>
> Not in this ticket: the companion, native mail, remote machines, `c11 usage`.
>
> Done when, in a sandbox guest on the mock route:
> 1. `c11 launch-agent --type dsh --prompt-file brief.md --delegated` shows the dsh chip and model, runs the brief, and the panel goes working, then idle.
> 2. A reply ending `Needs you: nothing` moves the panel to Done.
> 3. `c11 send` to the panel reports `delivered, submitted`; a send while the composer holds a draft is refused.
> 4. Mail to the panel rings the typed doorbell at idle and the agent reads it with `c11 mailbox recv --ack`.
> 5. Quit and relaunch c11: the panel reattaches with the same process. Kill the server: `c11 conversation resume` brings back the same session id.
> 6. With the plugin file made to throw, dsh still boots and the wrapper passes through.
> 7. A `dsh headless` run from the agent's own shell changes nothing about the panel: not its type, its conversation or its marks.
> 8. `dsh web` typed by hand keeps port 3080, opens its page once as `/web` does (in the default browser when terminal links go there), and gains the prompt; with `C11_DSH_CONSOLE_DISABLED=1` it does not.
> 9. The sign-in token is absent from `c11 read-screen` output and from saved scrollback.
> 10. Closing the panel leaves no dsh process behind.
> 11. While output streams, the panel is narrowed below the width of an unsent draft and widened again, twice: no output line is lost or joined to another.
> 12. A stdio MCP server that writes to its error stream does not disturb the prompt line.

Tests: the wrapper against a fake binary (`tests/test_agent_wrapper_interactive_marker.py` gains `dsh`); the plugin under Node against a stub context, in the agent-runtime CI job; logic tests for the manifest, strategy and screen readers. All inside the 30-second gate. The console's screen shapes are fixtures that the plugin's tests and the app's screen readers share (`tests/fixtures/dsh-console-screens.json`).

### T2: dsh web UI as a companion browser panel

> Give a dsh agent panel its web UI on demand, following step 6 of section 3 and section 6. The console command `/web` opens a c11 browser panel beside the agent, signed in and showing the bound session; a second `/web` re-points the existing panel instead of opening another. The plugin re-points the companion after a server restart and closes it when the server stops or the agent panel closes.
>
> Swift: one option on `c11 browser open` that takes the URL on stdin and keeps it out of the debug log (T0 found history and snapshots already hold only the bare address, because dsh redirects); a way to mark a browser panel operator-only, refusing agent automation as `c11 show` viewers do. The plugin selects the bound session through local storage: opened plainly, the page offers a workspace chooser.
>
> Done when, in a sandbox guest:
> 1. `/web` yields a browser panel whose page shows the bound session.
> 2. After the run, the sign-in token appears nowhere in c11's snapshot, browser history, events log, debug log, panel metadata or terminal text, and in no process's arguments.
> 3. Quit and relaunch c11: the companion is still signed in.
> 4. Kill and resume the server: the companion shows the same session on the new port.
> 5. With dsh's default permission mode, an approval shows the panel blocked in c11; the operator approving in the companion clears it and the turn continues. `c11 browser` clicks from another agent are refused.
> 6. Two dsh agents with companions open at once stay signed in to their own servers.
> 7. Closing the agent panel closes its companion and leaves no dsh process.
> 8. A second session started in the companion runs while c11 shows the panel idle, and the console says so.

### T3: dsh at fleet scale: native mail, remote machines, usage, upstream watch

> 1. Native mail route `dsh_plugin`: the plugin subscribes with `mailbox-native.mjs` and delivers the doorbell as a queued prompt at idle, accepted on the session's own inbox-claimed event; the typed doorbell stays the fallback; `C11_DSH_NATIVE_MAIL_DISABLED=1` opts out.
> 2. Remote machines: the relay kit ships the wrapper, patch and plugin; `launch-agent --type dsh --on <machine>` gives a working console; the companion opens in `c11 ssh` workspaces and is reported unavailable over `--on`.
> 3. `c11 usage` counts dsh sessions.
> 4. A scheduled lane on the build host installs the newest dsh release, runs the T1 and T2 guest checks on the scripted mock model, and opens a board ticket on red. Never a merge gate.
> 5. `sandbox-agent.sh` kind `dsh-live` on a hosted provider.
>
> Done when each item is shown in a guest (item 2 on a linked machine) and the lane has one green and one deliberately red run on record.

## 8. What breaks when dsh changes

dsh's README says "THERE WILL BE COMPATIBILITY-BREAKING CHANGES", and its upgrade guide already covers 25 pre-releases. The plugin is written so that most breaks cost one feature, visibly. Two can stop dsh from starting under c11, and both have the same escape: `C11_DSH_HOOKS_DISABLED=1` makes the wrapper pass through.

| c11 depends on | If it changes | Effect | Guard |
|---|---|---|---|
| `--patch` and insert-by-path | Flag or patch grammar changes | dsh refuses to boot: an unreadable patch is fatal | The T3 lane sees it first. The wrapper carries a short list of dsh versions known to be broken and passes through for those, printing one line |
| Web flags `--no-open`, `--port` | Renamed | dsh rejects the arguments and exits | The lane; the factory command history table in `Sources/AgentManifest.swift` moves old default commands forward |
| `agent/status`, session event names | Renamed | No working or idle, no Done | Feature checks; chip and detection still work |
| Session controller service (`create`, `resolveAgent`, `prompt`, `cancel`) | Signature changes | Console cannot submit, or resume opens a new session | Console prints that this dsh is newer than this c11 and gives the web URL |
| Web server service (`port`), the `webserver/entry-url` request, the loader's ready promise | Renamed or reshaped | No port line, no `/web` | Console still works; `/web` and `/url` say the address is unknown |
| Patch rows keep their identity by `id:` | Rule changes | Plugin applied twice or restarted on every edit | The plugin's cleanup leaves nothing behind (proven); the lane sees it |
| MCP client starts stdio servers with their error stream inherited | Unchanged is the risk | Their text would land on the prompt line | Standard error goes to a file at launch |
| Process output and terminal handling | dsh starts reading the terminal itself | Console and dsh compete for input | Console turns itself off when another reader is attached |
| Session id form and directory layout | Changes | Resume skips: the id fails validation or the directory is missing | Fresh launch; the strategy never types an unvalidated id |
| `DSH_PERMISSION_MODE` values | Renamed | Agents start stopping for approval | Blocked state shows in c11; the lane catches it |
| Sign-in URL, cookie, local-storage key | Any of them | Companion opens signed out, or on the wrong session | The page's own sign-in screen; console still works |
| Plugin compatibility gate | Starts requiring a declared range | Plugin disabled by dsh | Same as a plugin failure: dsh runs bare |

The scheduled lane in T3 is what turns these from operator surprises into tickets.

## 9. Decisions

1. **The console and the note by plugin** are allowed under the wrapper exception, with the sentence in section 5. The plugin mediates dsh's terminal output, and a hand-typed `dsh web` gains the prompt.
2. **Default posture:** `danger-full-access`, like every other kind's no-approval launch, and under dsh's default sandbox the agent cannot send or acknowledge c11 mail. It also turns dsh's sandbox off, which the dsh section of the skill says plainly. The command stays operator-editable.
3. **One server per panel on a shared dsh home.** c11 tracks only the bound session in each server.
4. **The scheduler: decided, and open to being overturned.** It stays on, with a storage folder per session for servers on a port of their own (section 5, item 4).
5. **Third-party TUIs.** c11 works with whatever profile the operator's command boots, and ships or recommends none.
6. **A general ACP panel:** not now. Reconsider when dsh's ACP streams text and carries questions, or when a second harness without a terminal UI turns up.
7. **Icon:** an SF symbol, as Pi and omp have.
