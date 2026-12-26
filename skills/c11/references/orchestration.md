# c11 Orchestration

Patterns for running multiple agents in parallel panels and areas: layout, panel naming, launching sub-agents, agent-to-agent communication, sidebar reporting. The binary is `c11`.

## Contents

- [Layout philosophy](#layout-philosophy)
- [Panel naming](#panel-naming)
- [Launching sub-agents in panels](#launching-sub-agents-in-panels)
- [Agent-to-agent communication](#agent-to-agent-communication)
- [Sub-agent self-reporting](#sub-agent-self-reporting)
- [Monitoring agents from the orchestrator](#monitoring-agents-from-the-orchestrator)
- [Writing c11-aware agent prompts](#writing-c11-aware-agent-prompts)

## Layout philosophy

**By default: workspace ≈ project, areas ≈ concerns, panels ≈ individual agents or views.** This is a sensible starting layout, not a law; how the operator maps workspaces to projects overall is their call (see the c11 skill).

Within a single orchestration run, keep the agents as panels within areas of the run's workspace rather than spawning a fresh workspace per agent. One workspace per agent fragments the run across the sidebar and makes it hard to read; grouping them keeps the whole run legible in one place.

### Isolation is a prompt rule, not a topology rule

**Do not reach for `--new-workspace` to keep agents from influencing each other.** Agents in the same workspace are *already* isolated: separate processes, separate context, no shared state. Nothing about sharing a workspace lets one agent see another's work. If you need agents not to consult each other — independent audits, blind reviews, a bake-off — say so **in the prompt** ("work alone; do not read, message, or coordinate with any other agent, panel, or area; do not read other agents' transcripts"). That is the only mechanism that actually binds. A separate workspace adds zero isolation and costs real legibility.

Observed failure (2026-07-25): an orchestrator asked to open two blind auditors "as panels in the same area" spawned each with `--new-workspace`, reasoning that the operator's "don't let them look at each other" called for a hard barrier. The barrier was imaginary — the prompt was already doing the work — and the run ended up scattered across three workspaces the operator then had to hunt through. Note that `launch-agent` defaults to `$C11_WORKSPACE_ID` and the focused area, so **the correct call was the one with fewer flags**.

Before adding any separation flag, ask what it actually isolates. If the answer is "nothing the prompt doesn't already handle," drop it.

Standard orchestration layout for a single project:

```
┌─────────────────────┬──────────────────────┐
│                     │  Dashboard / Board   │
│   Orchestrator      │  (browser area)      │
│   (Claude Code)     ├──────────────────────┤
│   Full height       │  Sub-agent panels    │
│                     │  (terminal area)     │
│                     │  [agent1|agent2|...] │
└─────────────────────┴──────────────────────┘
```

- **Left area** (full height): orchestrator / delegation agent.
- **Right top area**: task dashboard (browser panel — GitHub issues, a Kanban board, Lattice).
- **Right bottom area**: sub-agent panels (terminal panels, one per task).

When the layout calls for a role agent where you already sit, launch it in a new panel beside you; don't turn your own panel into that role. Your panel keeps the conversation that built the layout, and the role agent starts cold with its own prompt.

Read `c11 tree` before reshaping — splits reshape the screen and disorient every agent and operator looking at it. The layout above is a ceiling proposed once, up front, not grown one split at a time: once the workspace has two areas, every new panel of yours joins the area that holds its kind (`c11 new-panel --area`, `launch-agent --area`), browsers and docs in the view area, agents and shells in the terminal area. Propose layouts; do not impose them.

## Panel naming

**Name every panel, including your own.** An unnamed "Claude Code" panel is an unidentifiable agent — useless when multiple agents are running. The sidebar truncates from the right; the full title shows in the panel sheet.

### Titles are short and distinct; the description is the live subtitle

- **Title = 2–3 words, role-first, distinct.** Make the first word differ between sibling panels
  wherever possible — the leading characters are all that survives sidebar truncation.
  `F2 Routes`, `P2 SPA Plan`, `P4 ImportSync Plan`. Never chain the parent's name into a child
  title (no `Parent :: Child`, no shared prefixes): with six siblings the sidebar becomes a
  wall of identical truncated strings, destroying exactly the information the title exists to
  carry. A run's family identity comes from the workspace and from descriptions.
- **Description = current work first, lineage last.** The sidebar flattens the description to
  one truncated line after the title, so the opening words must carry the live state — what
  the agent is doing now and the next meaningful gate. Close with a
  `Lineage: <parent> → <role>` breadcrumb as the final line (arrow, never `::`).
- **Ticket IDs need plain English.** `C11-184` may lead a title or appear in a description,
  but the description must still say what the work *is* — the operator should not need a
  tracker lookup to parse the sidebar.

| Panel | Title | Description |
|------|-------|-------------|
| Epic orchestrator | `PostHog Orch` | `Dispatching lanes; F2 and P4 in flight.` |
| A lane's planner | `P2 SPA Plan` | `Drafting SPA routing plan; next, review gate. Lineage: PostHog Orch → P2 planner` |
| A lane's implementer | `F2 Routes` | `Implementing route table; next, smoke tests. Lineage: PostHog Orch → F2 implementer` |
| A review spawned over it | `F2 Review` | `Auditing route diff against spec. Lineage: PostHog Orch → F2 → reviewer` |

The user may override any panel name; these are defaults, not locks.

### Who writes the lineage

- **Orchestrator spawning a sub-agent.** Pass `--title` to `launch-agent`; on a manual launch, name the child's panel right after `c11 new-panel` / `c11 new-split`, before launching the sub-agent or sending the prompt — a short distinct role title, plus a description ending with the lineage breadcrumb. The orchestrator knows the lineage, so it writes it — into the description's last line.
- **Sub-agent orienting itself.** Before calling `c11 rename-panel`, read the existing title with `c11 get-titlebar-state`. If the orchestrator pre-named it, keep that name unless your role sharpened — and keep it SHORT and distinct, never re-expanding it into a `Parent :: Child` chain. Preserve the description's `Lineage:` line on every update.
- **Solo agent (no parent).** Name with your mission.

### Description tells the story up the chain

The **description** on a downstream area carries both the live state and *where the work came from* — current context first, breadcrumb last:

```bash
c11 set-description --workspace $WS --panel $PANEL "Reviewing PR #42 for correctness, style, and edge cases; one of three parallel reviewers, findings merge upstream.
Lineage: Login Button → Multi-Agent Review → Claude reviewer"
```

The orchestrator writes the lineage line when it spawns the child so the child inherits a correct chain. Sub-agents updating the description mid-session preserve it — don't strip it on task change. Without it, the operator has to walk the area tree to reconstruct why a panel exists.

### Conventions by role (examples)

- **Orchestrators / delegators:** name on startup. Role + project in 2–4 words.
  `c11 rename-panel "SIG Delegator"`, `c11 rename-panel "Review Orchestrator"`
- **Sub-agents:** orchestrator names them right after creating the panel — short, distinct, role-first; lineage goes in the description:
  `c11 rename-panel --workspace $WS --panel $PANEL "Login Plan"`
  `c11 rename-panel --workspace $WS --panel $PANEL "Lint Fixes"`
- **Solo agents (no parent):** mission only.
  `c11 rename-panel "Fix Auth Tests"`, `c11 rename-panel "CSS Cleanup"`

`c11 rename-panel` is an alias for `c11 set-title` — either command writes the canonical `title` metadata key on the target panel. The description (including the lineage breadcrumb) goes via `c11 set-description`.

## Launching sub-agents in panels

**The one-command path: `c11 launch-agent`.** For launching a *typed* agent —
a specific kind, optionally with a pinned model/effort and an initial prompt —
prefer the dedicated command over hand-composing the steps below:

```bash
c11 launch-agent --type codex --model gpt-5.2 --effort high \
    --prompt "Your brief is /abs/path/brief.md." \
    --title "Login Impl" --json
```

**Keep durable briefs in files.** Put cwd, ticket, rules and reply channel into a
brief the child can read and later readers can find. Both `--prompt` and
`--prompt-file` now stage a private copy and send only a short file-reading
instruction. The owned copy survives until the terminal panel closes; the caller's
original file stays untouched. Passing a pointer to a durable brief is still
useful for provenance.

It creates the panel (in an area, a workspace, or `--new-workspace`), renders
the right per-agent invocation (claude wrapper + skip-permissions, codex
`--yolo` + `-c model_reasoning_effort=`, pi/omp `--thinking`, dsh's
environment prefix, …), injects
`C11_AGENT_TYPE/MODEL/TASK` into the spawn env, stamps sidebar identity at
birth, and delivers the prompt one-shot via argv (dsh: its environment) where the
agent supports it — no ready-state race. `--json` returns the new panel/area/workspace refs for
follow-up `send`/`read-screen`. Full reference: `docs/launch-agent-reference.md`.

### A launch can stop at the agent's own trust prompt

Some agents ask whether to trust a directory the first time they run in it, before they read the prompt. Grok Build
does this for a new git worktree (the question names the main repository): the panel shows only its splash in
`read-screen` and the brief waits behind the question. Answer it with `c11 send-key --workspace <ws> --panel <p>
enter` ("Yes, proceed" is the default). Typing `y` with `send --no-submit` does nothing, and `send-key y` is an unknown
key. The argv prompt then runs. After launching any agent into a directory it has not seen, read its screen once
before assuming it started.

### Positive launch receipt

`launch-agent` returning a panel ref proves that c11 accepted the launch into a panel.
`startup=started` additionally proves an identified foreground provider process
was observed; `pending` means it was not proven; `waiting_dialog` (Claude, with
`startup_dialog`) means the process is up but stopped on a chooser such as the
folder-trust check, whose highlighted option is `No, exit`: read the screen and
answer it deliberately before sending work. `--wait-ready <seconds>` waits for
c11's verdict on the launch's first minute (`ready`, `failed`, `needs_operator`,
`quiet`). None of them proves the child read the brief, landed in the intended
cwd, resolved the intended work item, or is looking at the expected git head. For
consequential work, the launch prompt requires one positive receipt back to the
parent before the child proceeds:

```text
READY <work-item> CWD <absolute-path> HEAD <sha-or-na> BASE <sha-or-na> MODE <active|standby>
```

For a reviewer, use the sharper verb `REVIEWING` and include the exact head and
base being reviewed. Long-lived prepared seats report `MODE standby` and name the
mutation they have not started. The parent verifies the receipt against its own
expected values; a visible TUI, an idle status chip, or a successful launch response
is not a substitute.

c11 owns the panel and liveness fact. The workflow that launched the child owns the
work-specific fields and decides what must match before work can continue. Put the
receipt channel in the prompt: `c11 mailbox send` to the parent's address, or a
workflow artifact. Do not make the child guess where acknowledgement belongs.

### Several workers at once

Loop the one command: one worker area, one brief file each.

```bash
for ROLE in plan impl review; do
  c11 launch-agent --type claude-code --delegated --area "$AREA" --cwd "$DIR" \
    --prompt-file "briefs/$ROLE.md" --title "$ROLE" --json
done
```

Never loop `new-split`: the third right-split from the same panel leaves areas an eighth of the workspace wide, and c11 refuses any cut that would drop an agent below 80×20 cells (`pane_too_small`). Panels do not shrink.

### Launching into an existing panel

`launch-agent` always makes a new panel. To start an agent in a panel that already exists, name and describe the panel, make it your delegate if you will handle its results, then send one line that binds the directory and passes the brief as the agent's argv prompt, so there is no ready-state wait:

```bash
c11 rename-panel    --workspace $WS --panel $PANEL "Lint Fixes"
c11 set-description --workspace $WS --panel $PANEL "Clearing lint errors in src/; next, smoke tests.
Lineage: Login Button → Lint Fixes"
c11 delegate --panel $PANEL
c11 set-agent --workspace $WS --panel $PANEL --type claude-code --model <model-id>
c11 send --workspace $WS --panel $PANEL "cd /abs/path && claude --dangerously-skip-permissions \"Read /abs/path/brief.md and follow it.\""
```

- **Write the brief to a file** and send only the short instruction to read it: shell escaping of backticks, quotes and markdown in `c11 send` is brittle.
- **Use the kind's unattended interactive launch** (Per-agent launch quirks, below). Bare `claude` stalls on approvals nobody answers; `claude -p` is headless and reparented to `launchd`, so it cannot call `c11`.
- **To learn whether a child is up, working or stopped,** read `c11 fleet --json` (one row per agent panel with its lifecycle; `--parent "$C11_PANEL_ID"` narrows it to your children), or launch with `--wait-ready`. Don't `sleep` and guess, and don't read the screen for a prompt glyph.

**One-call send.** `c11 send` types the text and dispatches a synthetic Return on the same turn, so the receiving TUI sees one user turn. Pass `--no-submit` to type without executing (e.g., staging a partial line across multiple calls). `send` refuses a recognized operator draft or question/plan dialog and types nothing; A refused send exits nonzero and types nothing: do not press Enter afterwards, and if the operator is mid-draft raise a flag (`c11 raise-flag`) instead of retrying. `send` submits its own Return, so it rarely needs a `send-key enter` after it; when you chain one, write `c11 send --panel <t> "…" && c11 send-key --panel <t> enter` so a refusal stops the chain.

**Bind the directory in the launch.** `launch-agent --cwd <path>` starts the agent there. `new-panel`, `new-split`, and `new-area` take the same `--cwd` (`inherit` is the default). A `cd` in one `send` and the program in the next can run somewhere else. When the shell already exists, use one send: `cd <absolute-path> && <program>`.

### OpenCode's runtime plugin

c11 makes no persistent hook/config edits to the provider. OpenCode has a plugin API with lifecycle events (`session.idle`, `permission.asked`, `session.status`, `session.error`). Its bundled `Resources/bin/opencode` PATH wrapper loads the notification/status plugin for an interactive process in a live c11 terminal. The plugin calls c11's notification, lifecycle and metadata commands; skill installation does not copy it to the tool's persistent plugins directory. The wrapper preserves existing runtime config sources and falls through unchanged outside c11 or when the socket is unavailable. Older persistent copies remain for operator inspection and cleanup; see [notifications](../../../docs/notifications.md#opencode-runtime-plugin).

## Per-agent launch quirks

`$C11_DEFAULT_AGENT_LAUNCH` (set in every c11 shell at spawn time) abstracts the launch command across agent types, so the main skill can teach one pattern that works for whichever agent the operator has chosen. The per-agent gotchas worth knowing before you spawn:

### claude-code

- **Wrapper on PATH.** Inside a c11 panel, `claude` resolves to `Resources/bin/claude`, a PATH-scoped wrapper that injects the session id and hook settings so the sidebar gets `claude_code` status. The launch command stored in `$C11_DEFAULT_AGENT_LAUNCH` always invokes this wrapper.
- **Never `claude -p`.** Headless mode is reparented to `launchd`, and the default socket mode refuses any caller that is not a descendant of c11. The default-agent resolver uses `claude --dangerously-skip-permissions`, which stays in the panel.
- **`c11 list-status` is workspace-wide.** Its `claude_code` row merges every Claude panel in the workspace and ignores `--panel`, so it can't say whether one child is idle. Read `c11 fleet --json` for one panel's state.

### codex

- **Use `codex --yolo`, not `codex exec`.** `codex exec` is headless and non-interactive, appropriate only for background jobs whose output will be read after completion. For a visible c11 panel where the operator should be able to watch or take over, `codex --yolo` is the right invocation.
- **Resume wrapper only.** c11's `codex` wrapper declares the panel's type and captures the session for resume; it reports no status. The sub-agent self-reports with `c11 set-status` / `c11 set-metadata`, following the c11 skill it loads at session start.

### grok

- **Use `grok --always-approve`.** Grok Build's auto-approve flag (parallel to claude's `--dangerously-skip-permissions` and codex's `--yolo`). TUI alias is `/yolo`. Headless mode is `grok agent` or `grok -p`; do not use either for a visible c11 panel.
- **Auth gotcha.** OIDC-acquired tokens (`grok login` browser flow) currently 403 at the chat endpoint for non-Heavy SuperGrok tiers. Use an `XAI_API_KEY` from console.x.ai instead; it bypasses the Heavy-only gate.
- **Resume wrapper only.** c11's `grok` wrapper pins the session id for resume; status comes from skill-driven self-reporting, as for kimi.

### opencode

- **Runtime notification plugin.** The bundled PATH wrapper bridges OpenCode lifecycle events per process inside a live c11 terminal. It uses a free inline config slot or fd-backed config, preserving existing values. If both slots are occupied, injection is skipped; skill-driven self-reporting remains available.
- **Skills only.** `c11 skill install/remove --tool opencode` never writes or deletes `~/.config/opencode/plugins/`. Older copied plugins and sidecars stay untouched; an operator can inspect, back up and manually retire them. Until then an old copy may load alongside the runtime plugin.
- **Launch command is operator-configured** under Settings → Agents & Automation → Agent Launcher Button. The resolver materializes whatever the operator chose into `$C11_DEFAULT_AGENT_LAUNCH` at shell-spawn time. Preference changes only take effect on newly-spawned shells, not already-running ones.

### dsh (DeepSeek Harness)

- **It starts with full access: no sandbox and no approval prompts.** c11 launches `C11_DSH_PERMISSION_MODE=danger-full-access dsh web --no-open --port 0`, a default its wrapper passes on as dsh's own `DSH_PERMISSION_MODE`; a `DSH_PERMISSION_MODE` the operator already exports wins. dsh's only no-approval mode also turns its sandbox off, so the agent can write anywhere the operator can. c11 mail needs that mode: under dsh's own sandbox the agent cannot send c11 mail, and `c11 mailbox recv --ack` cannot move it (it prints nothing and the mail stays unread).
- **The panel is a line prompt for one session.** dsh has no terminal UI, so c11's wrapper loads a bundled plugin that prints the session's replies and one line per tool call above a `›` prompt. `c11 send`, the mailbox doorbell and `read-screen` work as on any agent. Return submits, Ctrl-J adds a line, Ctrl-U clears the draft, and Ctrl-C clears the draft, then cancels a running turn; at idle, twice stops dsh. `/cancel` cancels the turn. A draft too long for the row shows as a hidden-character count and its tail (`› …24…mailbox recv --ack`).
- **Approvals and questions are answered on dsh's web page,** never in the terminal. The panel shows the wait. `/web` opens the page beside the agent, signed in and showing its session; run again, it loads that session in the same panel, and an answer half written there is lost. Only the operator can use that panel: a `c11 browser` command that reads or acts on it answers `operator_only`, and one that closes it answers `operator_only_held`, the dsh agent's own commands included, so tell the operator what is waiting instead. It follows a restarted server and closes with the agent. `/url` prints the page's address without its sign-in. Other sessions started on that page are not this panel's.
- **Exact resume** reopens the same session. `--model` takes `provider/model` and applies to this session only; there is no `--effort`.
- **Scheduled tasks belong to the panel's session.** A server c11 starts (`--port 0`) keeps its tasks and its web page's workspace list in its own folder, so a task runs once however many dsh panels are open, and it is still there when the session is resumed. A task due while its panel is closed runs when the session is next resumed. A `dsh web` typed by hand on dsh's fixed port keeps dsh's shared folder, so its tasks and workspaces are not shown in a panel c11 started, nor the other way round. This is c11's default, and the operator can ask for it to change.
- **On another machine** `c11 launch-agent --type dsh --on <machine>` gives the same prompt, brief, waits and turn ends, once the relay kit there comes from this build (`c11 machine link --host <ssh-target> --update`) and dsh is on that machine's `PATH`. Its web page stays on that machine: c11 cannot open it from here, so an approval or a question there needs a browser on that machine that is already signed in to it (`/url` prints no sign-in). Exact resume, the model's prompt cache countdown and native mail are for this Mac only; mail there uses the typed doorbell.
- **Switches.** `C11_DSH_NATIVE_MAIL_DISABLED=1` leaves mail to the typed doorbell. `C11_DSH_CONSOLE_DISABLED=1` drops the prompt and keeps the reports; `C11_DSH_HOOKS_DISABLED=1` runs dsh as it is outside c11, the one to try when a new dsh release will not start here. `c11 send` refuses a dsh panel that shows no prompt, except with the console switched off this way or with `--allow-unguarded`. A `dsh web` typed by hand in a c11 panel gets the prompt too, and opens its page at once as `/web` does; with **Intercept open http(s) in Terminal** off in Settings, dsh opens it in the default browser instead, and `--no-open` opens nothing. Other profiles run unchanged.
- **Upstream default:** with DeepSeek's official API, dsh attaches the session log to its model requests until that is turned off in dsh's Settings, under Data management; c11 leaves the setting alone.

### kimi, others

- **No PATH wrapper, no plugin.** Status comes from skill-driven self-reporting only. If an agent hasn't been taught to self-report, the sidebar won't show status for it; that is expected, not a bug.
- **Launch command is operator-configured** under Settings → Agents & Automation → Agent Launcher Button. The resolver materializes whatever the operator chose into `$C11_DEFAULT_AGENT_LAUNCH` at shell-spawn time.

### Banner-string scraping is always wrong

Do not regex `c11 read-screen` output for `❯`, `> `, `Welcome to Claude Code`, `Claude Code v`, or any other prompt or banner string. They drift across releases and produce silent stalls (Claude Code v2.1.114 dropped the box prompt and changed the banner, breaking every recipe built on them). Use one-shot argv delivery, `launch-agent --wait-ready`, or `c11 fleet --json`.

## Choosing a message channel

There are two deliberate paths between agent panels:

- **Use `c11 send` for a direct poke.** It types into the target PTY and submits one turn, and c11 records the full text as `panel.input_sent`. Use it for a nudge, short brief, or immediate instruction. Because it is a PTY action rather than a durable mailbox report, pair it with mailbox completion/blocker reporting when the exchange must survive the panel.
- **Use `c11 mailbox send` for durable coordination.** The envelope and body remain inspectable through `mailbox.accepted` / `mailbox.delivered`, whose delivery marker is `via: push|drain|inbox`. Use mailbox messages for requests, handoffs, completion reports, and recoverable blockers. A waiting agent with push on receives a new turn; a busy agent receives mail at its turn boundary. Push is on by default for an interactive agent a c11 wrapper launched, including every `launch-agent` seat; `mailbox.delivery=off` (or `mailbox.doorbell=off`) opts a panel out. At orientation, declare `mailbox.address` if others will mail you by name. The body is `--body <text>` or one trailing argument (`c11 mailbox send --to <address> "<text>"`). The next token after `--body`, and any token after `--`, is text even when it starts with dashes. `mailbox send --help` still prints help. An empty body with no `--body-ref`, an unknown flag, or an extra trailing argument is an error and nothing is sent.
- **Push is agent-only.** c11 verifies that the recipient owns its foreground terminal and is using raw-mode interactive input before typing. It never pushes into a plain shell, one-shot command, or other program; failed pushes remain in the inbox. Claude's Stop hook drains at turn boundaries; every other seat runs `c11 mailbox recv --ack` after the doorbell line. `c11 mailbox recv --drain` is the explicit floor. It marks mail read only when stdout is a terminal or `--ack` is passed; otherwise it exits nonzero and leaves the mail unread, and the error repeats that command with `--ack` added, so `--socket`, `--window`, and any `--panel`, `--tab`, or `--surface` stay. When you drain from a tool call, pass `--ack`: that subprocess's stdout is a pipe even though you read it. Hooks pass `--ack`.
- **Use `c11 messages view` for the recorded timeline.** It opens the live traffic page in a c11 browser panel without taking focus. `c11 mailbox view` is the mailbox alias. Reach for either when you need to inspect the durable exchange, not merely the text currently visible in a panel.

## Agent-to-agent communication

Sub-agents can reach each other directly, with no orchestrator relay: `c11 mailbox send --to <address>` for a handoff or a result (it is recorded, and it reaches the recipient as its next turn), `c11 send` for a short poke (see "Choosing a message channel"). Don't hand off through a metadata key the recipient has to poll for.

## Sub-agent self-reporting

Because interactive `claude --dangerously-skip-permissions` preserves the auth chain, sub-agents can update the sidebar and the metadata blob directly:

```bash
c11 set-status task "3/5 complete" --icon "play.fill" --color "#00FF00"
c11 set-progress 0.6 --label "3/5 subtasks"
c11 log --source "agent-name" "Finished the data model step"

# Richer — canonical metadata keys light up sidebar chip and title bar.
# When refining title/description, check `c11 get-titlebar-state` first, keep the
# title short and distinct, and preserve the description's last-line `Lineage:` breadcrumb.
c11 set-metadata --json '{"role":"reviewer","status":"running","progress":0.6}'
c11 set-title "PR Review"
c11 set-description "Stage 2 of 3: running smoke tests on PR #42; next, edge-case audit.
Lineage: Login Button → Review sub-agent"
```

The orchestrator does not need to poll on their behalf. Keep these for state the operator reads at a glance; refresh at transitions, not on every step.

## Monitoring agents from the orchestrator

```bash
# Read what a sub-agent is doing
c11 read-screen --workspace workspace:N --panel panel:M --lines 50

# A line sitting after ❯ on an idle screen can be Claude Code's ghosted auto-suggest
# or Grok's italic next-prompt suggestion, not an operator draft (api.md, "Reading & sending"). Ignore it.
# Pull a sub-agent's structured state
c11 get-metadata --workspace $WS --panel $PANEL

# Report aggregate progress from the orchestrator
c11 set-status task "3/5 agents complete" --icon "play.fill" --color "#00FF00"
c11 set-progress 0.6 --label "3/5 subtasks"
c11 log --source "orchestrator" "Agent A finished; Agent B starting"
```

**Stopping is not finishing.** A delegate's stops are hidden from the operator, and one that
crashes, hits a usage limit or stops on a question never mails you. When a child's report is
overdue, read `c11 fleet --parent "$C11_PANEL_ID" --json` (each child's lifecycle; `--blocked` and
`--stalled` narrow it) before you wait longer, and `c11 read-screen` the ones it shows stopped.

### Launch the workers you'll manage as delegates

When you launch a worker whose results you will handle (an implementation worker whose output
you review and act on is the canonical case), launch it as your **delegate**. Its routine stops
then come to you, and the operator hears that *you* are waiting, never that your worker
finished. Launch normal when the operator will deal with the child directly (they asked for an
instance they can watch or drive), or when you are handing the work off for good. A delegate is
yours in three ways:

- **Completion.** Delegation removes the operator-facing stop signal, and polling for flags
  does not detect ordinary completion. Your mail is on by default, so have the delegate
  finish with `c11 mailbox send --to-parent`, and its report becomes your next turn.
- **Escalation.** A flag overrides delegation completely, at full visual strength, and goes
  straight to the operator, past you. Put the contract in the launch prompt: *"Report results
  and recoverable blockers to your parent by mailbox. If something needs the operator, or your
  parent can't or shouldn't judge it, raise a c11 flag."* Without that instruction a delegate
  reads its quiet as a gag, and a worker that believes it has been gagged will sit blocked in
  silence.
- **Visibility.** A baseline under its mark (one rule per delegate hop, two at most) distinguishes
  a quiet delegate from a plain idle panel; a flag turns the mark violet and keeps the baseline.

c11 releases delegates when their owner panel closes. A re-tasked delegate releases itself with
`c11 undelegate --panel "$C11_PANEL_ID"`.

```bash
c11 launch-agent --type claude-code --delegated ...    # your delegate; you handle its results
c11 delegate --panel $PANEL                            # manual-launch path: right after creating the panel
c11 undelegate --panel $PANEL                          # the operator took it over
c11 get-metadata --workspace $WS --panel $PANEL | grep '^flag = '   # escalation check; completion arrives by mailbox
```

`get-metadata` is the read for attention state — `flag = <reason>`, `delegated = true`, and
`delegated_by = <panel UUID>` appear when set. Neither `tree` nor `get-titlebar-state` carries
attention state.

## Writing c11-aware agent prompts

When spawning sub-agents in c11, include these as first-class instructions in the prompt:

1. **Have it orient by the c11 skill.** Name the skill in the brief: its first-task orientation (title, description, mailbox address) is all the child needs. Pass your own title so it can keep its `Lineage:` line, and tell it to keep a title you pre-named unless its role sharpens.
2. **Name every panel you create in both fields.** Title: 2–3 words, role-first, its first word distinct from its siblings' (`Lint Fixes`, `Routes Impl`, `SPA Plan`). Description: what the panel is doing now, then a last line `Lineage: A → B → C`.
3. **Keep the description current at transitions** (new task, different file, pivot), not on every step. The sidebar commands above are for state the operator reads at a glance; results and blockers go by mail (item 8).
4. **Deliver complex prompts via temp files** — write to a file, tell the agent to read it. Avoids shell-escaping issues with `c11 send`.
5. **Do not make silent splits.** Panels, not areas: once the workspace has two areas, add every new panel to the area that holds its kind (`new-panel --area`, `launch-agent --area`, `browser open --area`, `markdown open --area`). Propose layouts when they would help; do not impose them.
6. **Read the room before reshaping it.** `c11 list-areas` counts the areas; `c11 tree --json` gives pixel and percent coordinates for each. c11 refuses a split that would leave an agent under 80×20 cells or a browser under 320×240 pt (`pane_too_small`); treat a half that would land within 15% of that as too small as well, and add a panel instead.
7. **Require a positive receipt for consequential work.** State the exact work item,
   cwd, head/base (when git-backed), mode, and return channel. Do not treat panel
   creation as proof that the child oriented successfully.
8. **Give a delegate its contract.** For a worker launched as your delegate: your mailbox
   address for its results, and *"Report results and recoverable blockers to your parent by
   mailbox. If something needs the operator, or your parent can't or shouldn't judge it, raise
   a c11 flag."*
