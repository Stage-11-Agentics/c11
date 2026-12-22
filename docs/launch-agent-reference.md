# `c11 launch-agent` — launching typed agents

## Workspace mission

Agent launches read `C11.md` only at the target workspace's stable root. A valid
file supplies `C11_MISSION_FILE` in the launched agent's environment. The launch
prompt is never changed: the caller's task is delivered verbatim, and a
promptless launch stays promptless. This applies to CLI, saved config,
existing-panel and UI launches. No tenant configuration is changed and c11
never writes C11.md.

An existing workspace's mission does not follow `--cwd`. A new workspace uses
its newly established root; rootless and remote workspaces do not look up local
files. A missing, empty, invalid UTF-8/binary, symlink, nonregular or over-64-KiB
file leaves the launch usable and clears the variable to
an empty value, including inherited or caller-supplied values. A root change
during preparation rejects the stale launch with `launch_context_changed`;
retry against the current root. Running agents keep their launch context.

Workspaces sharing a root share the first marked mission paragraph in C11.md
(`## Mission` or `**Mission.**`), or its first prose paragraph if unmarked.
Per-workspace headings are notes, not selectors. Embedded C11 blocks in
AGENTS.md/CLAUDE.md are not native discovery sources in this version. The full
file remains context for agents; the native card shows a single sentence and
a bounded paragraph tooltip, refreshed in the background on file changes.

The canonical reference for launching a typed coding agent into a c11 panel with
one command: correct invocation for the agent's CLI, model/effort pinned, identity
stamped at birth, machine-readable refs back to the caller.

```
c11 launch-agent --type <kind>
    [--model <id>] [--effort <tier>]
    [--system-prompt-mode inherit|append|replace]
    [--system-prompt <text> | --system-prompt-file <path>]
    [--task <id>]
    [--area <ref> | --workspace <ref> | --new-workspace] [--split <dir>] [--cwd <path>]
    [--prompt <text> | --prompt-file <path>]
    [--title <text>] [--flag <reason>] [--suppressed]
    [--env KEY=VALUE ...] [--json]
```

`launch-agent` is the programmatic sibling of the A button. Where
`c11 default-agent launch` launches *whatever the operator configured as the
default*, `launch-agent` launches *a specific agent kind* — the primitive an
external controller (a Stream Deck, a MIDI deck, another agent) needs to say
"give me a Codex on gpt-5.2 in a new workspace, prompted with this brief."

## Why one command

Hand-composing agent launches means re-implementing, per caller: the claude PATH
wrapper + `--dangerously-skip-permissions`, codex `--yolo` (never `exec` for a
visible panel), per-CLI model/effort flag syntax, `C11_AGENT_TYPE/MODEL/TASK`
env declaration, `set-agent` metadata, and panel naming. c11 already knows every one
of these facts (`AgentRegistry`, `DefaultAgentConfigStore`,
`DefaultAgentResolver`); `launch-agent` makes it own them at the launch site.

## Semantics

### Agent kind (`--type`, required)

One of the built-in kinds — `claude-code`, `codex`, `grok`, `kimi`, `opencode`,
`github-copilot`, `pi`, `omp`, `dsh` — or any kebab-case custom kind with a user launch
template on disk (see [Custom kinds](#custom-kinds)). An unknown kind with no
template is an error (`unknown_agent_type`), never a guess.

### Base command resolution

The launch line starts from the same command the A button would use, so
`launch-agent` stays coherent with **Settings → Agents & Automation → Agent
Launcher**:

1. The operator's per-agent Settings command, else
2. the registry factory command (`claude --dangerously-skip-permissions`,
   `codex --yolo`, …).

Project config `.c11/agents.json` (walk-up from the launch cwd) contributes only
agent kind, model and effort. The command, environment and prompts always come
from operator Settings, with factory defaults when no Settings entry exists.
Project model and effort must be ASCII values of at most 128 characters, start
with a letter or digit, and contain only letters, digits and `._/:@+,%[]-`.
Effort must also match the kind's allowed values when declared. Invalid values
keep the operator's setting.

Operator `envOverrides` from Settings are applied to the spawn env.

### Model and effort (`--model`, `--effort`)

Injected as flags using the **launch template** for the kind (below) — the
per-CLI syntax is data, not caller knowledge. Precedence per field:

1. a flag the operator hardcoded into the configured command (never duplicated),
2. the `--model` / `--effort` CLI argument,
3. the model/effort pinned in Settings (project entry beats user entry),
4. nothing — the agent's own ambient default.

If the kind's template declares no model (or effort) syntax and the caller passed
`--model` (or `--effort`), the launch fails with `model_flag_unsupported` /
`effort_flag_unsupported` rather than silently dropping the request. When a
template declares an allowed-values list (claude effort tiers, pi/omp thinking
levels), the value is validated early with a friendly error; otherwise it is
passed through and the agent CLI enforces.

### System prompt (`--system-prompt-mode`, `--system-prompt` / `--system-prompt-file`)

A launch-time override of the agent's system prompt, injected as a flag using
the kind's launch template — data, not caller knowledge. Three modes:

- `inherit` (the absence of the flag): leave the harness default untouched — no
  flag injected. This is the default when `--system-prompt-mode` is omitted.
- `append`: add the text on top of the harness default (claude
  `--append-system-prompt '<text>'`).
- `replace`: supplant the default with the text (claude `--system-prompt
  '<text>'`). An **empty** text is allowed and intentional — the blank-slate
  launch (`--system-prompt ''`).

The text rides `--system-prompt <text>` (inline) or `--system-prompt-file
<path>` (mutually exclusive, for prompts longer than a sentence). Unlike
`--prompt-file`, an **empty** system-prompt file is accepted (it is the blank
slate). System-prompt text is free-form prose and is always single-quoted, the
same treatment as the positional initial prompt.

Precedence, top wins (mirrors `--model`/`--effort`):

1. a system-prompt flag the operator hardcoded into the configured command
   (either `--append-system-prompt` or `--system-prompt` — c11 injects nothing
   on top, with a warning if a mode was also requested),
2. the `--system-prompt-mode` CLI request,
3. the system prompt pinned in Settings (the config base layer),
4. nothing — inherit.

If the kind's template declares no system-prompt syntax and the caller passed a
non-`inherit` `--system-prompt-mode`, the launch fails with
`system_prompt_unsupported` rather than silently dropping the request. **v1 seeds
the axis for `claude-code` only**; every other built-in (and custom kinds) has no
system-prompt axis, so a non-inherit request for them errors. The system-prompt
flag renders after `--model`/`--effort` and before the positional prompt.

### Placement (`--area` | `--workspace` | `--new-workspace`)

- Default: a new panel in the caller's area (the focused area of the current
  workspace — same target the A button would hit).
- `--area <ref>`: a new panel in that area.
- `--workspace <ref>`: a new panel in that workspace's focused area.
- `--split <right|down|left|up>`: a new area beside the target area (the
  `--area`, else the workspace's focused area) holding the agent, instead of a
  new panel inside it, so laying out agents leaves no idle shell behind. Not
  with `--new-workspace`. Four launches make a 2x2 grid: the first with
  `--new-workspace`, then `--split right` and `--split down` on its area, then
  `--split down` on the second agent's area. Pass `--workspace <workspace_ref>`
  with each `--area <area_ref>` (both from the earlier launch's `--json`): from
  an agent's terminal, `--area` alone is looked up in the caller's workspace.
- `--new-workspace`: a fresh workspace whose first terminal is the agent. The
  identity env rides workspace creation (present at PTY birth); the launch
  line is *typed* into the interactive shell (queue-until-ready), not baked as
  the ghostty spawn command — a spawn command execs over the shell, so agent
  exit would kill the panel, and it skips shell rc.

The launch cwd resolves in this order:

1. explicit `--cwd <path>` (resolved CLI-side relative to the caller and
   validated server-side),
2. the target workspace's stable root directory, when set,
3. the launching panel's cwd (the fallback for rootless workspaces, and for
   a root that no longer exists),
4. home.

This is the same rule every new terminal in a workspace follows: panels, splits,
the panel-bar agent button, `default-agent launch`, `new-panel`, `new-split`,
and `new-area`. Set a root during creation with `c11 new-workspace --root
<path>` (or `--cwd`, which establishes the same root by default); a workspace
created without one starts in the selected workspace's root and adopts the
first directory its focused shell reports, other than `~` or `/`. Read it with `c11 get-workspace-root`, edit or clear it
with `c11 set-workspace-root <path>` / `c11 set-workspace-root --clear`, or from
the title-bar info button and the sidebar row's Workspace Root menu. A cleared
root stays cleared.

Any resolved cwd inside a linked git worktree proceeds with one coded warning.
The warning names the absolute worktree path and carries code
`linked_worktree_cwd`. Explicit `--cwd` remains permitted; a configured
workspace root also counts as explicit intent. A launching-panel cwd is
marked inherited, but is warning-only because linked worktrees are the normal
Lattice delegator shape.

Project `.c11/agents.json` discovery uses this same resolved cwd, so the config
selected for a launch cannot silently come from the GUI app process's cwd. If
no cwd resolves, project lookup is skipped and the user default applies. The
walk remains deepest-first through ancestors toward `/`; this newly makes
ancestor configs reachable from real project paths. A malformed config remains
a silent miss. Project config is executable launch policy (`command` and env
overrides); trust gating is pre-existing and remains outside this change.

Launches never steal focus or selection —
`agent.launch` is not a focus-intent method under the socket focus policy, so
the new panel is created unfocused regardless of flags (`--no-focus` is
accepted as a no-op for symmetry with `new-panel`).

### Identity at birth

The new PTY spawns with `C11_AGENT_TYPE`, `C11_AGENT_MODEL`, `C11_AGENT_TASK`
in its environment, and the panel metadata
is stamped server-side before the launch line is typed: `terminal_type`, `model`,
`task` (source `declare`), plus the panel title (`--title`, else the standard
launch placeholder). The sidebar chip, title bar, and `c11 tree` are correct with
zero post-hoc calls; wrappers and skill-driven self-reporting only refine from
there.

`--env KEY=VALUE` (repeatable) adds caller extras to the spawn env after the
operator's configured overrides (caller wins on collision).

### Attention at dispatch (`--flag`, `--suppressed`)

Both apply to the new panel before command delivery, so the attention state is
correct from the first frame. `--flag <reason>` raises a sticky flag — reserved
for operator-designated priority missions (pair with the caller relaying explicit
operator intent). `--suppressed` marks the worker parent-owned: routine
completion never reaches the operator, and the launching agent owes it a
completion channel and the flag-escalation contract. Semantics live in the c11
skill card's attention model; parent-side patterns in
`skills/c11/references/orchestration.md`.

### Prompt delivery (`--prompt` | `--prompt-file`)

Both flags preserve the supplied UTF-8 text in a private c11 runtime file. The
shell receives only a one-sentence pointer that names the owned path as the
agent's brief; its wording lives in `Sources/LaunchPromptDelivery.swift` alone.
An `agent.launch` caller may pass `prompt_headline`, one line that leads that
instruction so the panel shows what the task is (the Chaos Wizard names each
piece this way). c11 folds it to one printable line of at most 360
characters and shell-quotes it with the rest:

- `positional` appends the quoted instruction to argv (Claude, Codex, Grok,
  pi, omp).
- `flag <name>` appends the quoted instruction through the template's flag
  (opencode `--prompt`).
- `env <NAME>` puts `NAME='<instruction>'` in front of the command (dsh
  `C11_AGENT_PROMPT`); c11's bundled plugin submits it as the first message.
- `post-boot` waits until the launcher has actually received its Return, then
  waits 2.5 seconds before submitting the instruction (kimi, github-copilot).
  An unattached terminal never queues both submissions into one buffer. The TUI
  delay remains best effort; it does not detect readiness.

`--prompt-file` reads the caller's file and stages an independent copy. c11
never deletes or rewrites the caller's file. Owned directories are mode 0700 and
files 0600; creation rejects symlinks and existing files. The owned copy remains
readable until its terminal panel closes, then is removed asynchronously. A crash
can leave files in that process's runtime directory; there is no cross-process
sweep. Saved `config launch` uses the same delivery. Settings' Claude initial
prompt and `default-agent launch` also stage copies; Settings retains its existing
unsent initial-prompt behavior for other kinds. System-prompt flags are unchanged.

### Output

Human-readable by default; `--json` prints one object:

```json
{
  "ok": true,
  "agent": { "type": "codex", "model": "gpt-5.2", "effort": "high", "task": "sekhem-42" },
  "command": "codex --yolo --model gpt-5.2 -c model_reasoning_effort=high",
  "window_ref": "window:1",
  "workspace_ref": "workspace:4",
  "area_ref": "area:9",
  "panel_ref": "panel:341",
  "startup": "started",
  "startup_process": { "pid": 1234, "executable": "/path/to/codex" },
  "prompt_file": "/path/to/c11/runtime/launch-prompts/process/file.txt",
  "cwd": "/path/to/project",
  "cwd_source": "workspace_root",
  "config_source": "/path/to/project/.c11/agents.json",
  "warnings": ["workspace root (explicit intent) '/path/to/project' selects linked git worktree '/path/to/project' on 'fix/example'; launch is proceeding."],
  "warning_details": [{
    "code": "linked_worktree_cwd",
    "message": "workspace root (explicit intent) '/path/to/project' selects linked git worktree '/path/to/project' on 'fix/example'; launch is proceeding.",
    "data": {
      "cwd": "/path/to/project",
      "worktree_path": "/path/to/project",
      "worktree_basename": "project",
      "branch": "fix/example",
      "cwd_source": "workspace_root",
      "explicit_intent": true
    }
  }],
  "workspace_id": "…", "area_id": "…", "panel_id": "…"
}
```

Refs are immediately valid targets for `send`, `read-screen`, `set-*`.

With `--on <machine>`, `cwd` is the `--cwd` path on that machine, with `cwd_source: "explicit"`. When `--cwd` is not given, both are null: the terminal starts in the workspace root's home-relative path there if it exists, else that machine's home. `config_source`, `warnings` and `warning_details` still describe this Mac's workspace root and binaries, not the other machine.

`startup` is `started` only when c11 observes an identified provider process
in the terminal's foreground process group. `startup_process` contains its PID
and executable, without arguments. This does not prove TUI readiness or that the
agent read the prompt. Unknown commands, missing executables, shell continuation,
and unavailable process evidence remain `pending`, with null process evidence.
For `claude-code`, after the process is seen c11 also reads the screen once, for at
most 2.5 seconds inside the same deadline. If Claude is stopped on a chooser that a
bare Return would answer (its folder-trust check highlights `No, exit`), `startup` is
`waiting_dialog` and `startup_dialog` names it (`trust`, or `plan` for the plan
chooser); the process evidence is still returned. A drawn composer, an undrawn or
unreadable screen, and every other kind stay `started` or `pending` as above. Answer
the chooser yourself (`c11 read-screen`, then `send-key`) before sending the seat any
work; `send`, `feed answer` and the mailbox doorbell refuse while it is up, and a
post-boot prompt (Codex, Grok and the other kinds that type their brief) waits behind
it for up to ten minutes and is then dropped, never typed into it.
Errors return the existing nonzero failure response. Observation lasts at most
five seconds within the launch handler's shared eight-second main-admission
and observation deadline. Human output includes `startup=<state>` (and `dialog=<kind>` for `waiting_dialog`).

### The launch watch and `--wait-ready`

`startup` above is decided inside the call. After it returns, c11 keeps
watching the new panel for up to 60 seconds for any launch (`launch-agent`, the
A button, the agent picker, saved configs; local or `--on`). Each tick (1 s)
looks at no more than three watched panels, longest-unlooked first: one
non-blocking viewport read (a busy renderer skips the look) matched on its bottom
40 lines, the journal's cached turn edges, and for an unprompted Claude Code its
composer. It stops early once the agent is clearly up: a turn ended, a prompted
agent has been in its first turn for 8 seconds with no failure, or an unprompted
Claude Code shows its composer. Signatures match only the forms the shell and
Claude Code draw, at a line's start (after Claude's `⏺`/`⎿` markers), with a
wrapped line joined to the next; once a turn has started only Claude's own
marked error lines count, so the agent's prose never does.

| verdict | when |
|---|---|
| `ready` | the agent is up (`evidence`: `turn_ended`, `working`, `composer_ready`) |
| `failed` | a failure line is on screen; `cause` is `not_installed` (`<bin>: command not found`, `Error: <bin> not found in PATH`, before the agent runs), `usage_limit` (`You've hit your … limit`), `not_logged_in` (`Login expired`, `Not logged in`, `Please run /login`) or `api_error` (`API Error`, not while Claude says it is retrying) |
| `needs_operator` | `cause` `trust_folder`: Claude asks whether the folder is trusted. Only the operator answers it; c11 never writes `~/.claude*`. Watching continues for up to 180 seconds; when the agent comes up c11 clears its note and lowers its own flag |
| `quiet` | 60 seconds with neither (c11's note, if any, is cleared) |

On `failed` or `needs_operator` the panel's description becomes one sentence
naming the agent, machine and cause ("Claude Code on the Linux host didn't start: claude is
not installed there.", "Claude Code on the build host is waiting for you to trust
~/Projects/x.") and c11 raises a flag on it (`by c11`).

`--wait-ready <seconds>` (1-600) makes `launch-agent` wait for that verdict.
`--json` then carries `launch_watch`: `verdict` (`timeout` when the wait ended
first, `unavailable` when the app has no watch for the panel), `cause`,
`message`, `line` (the matched screen line), `evidence`, `machine`, `seconds`,
and `tick_ms_max` (the watch's costliest main-thread tick; budget 2 ms). Each
poll is bounded by the time left, so the wait never overruns. Human output adds `startup: <verdict>[: <message>]`. Exit
status: 0 ready, 1 failed, 4 needs_operator, 5 quiet, timeout or unavailable. The socket
method is `agent.launch_status` (`panel_id`), a lock-guarded read kept ten
minutes. `scripts/c11-pathfinder.sh` uses it.

### Errors and warnings

Errors are structured (`--json` gives `{"ok":false,"error":{"code":…,"message":…}}`):

| code | when |
|---|---|
| `unknown_agent_type` | `--type` is not a built-in kind and no user template exists |
| `empty_command` | the kind resolved to an empty launch command (unconfigured `custom`/template) |
| `ambiguous_launch_command` | the kind takes its model or prompt as assignments before the command (dsh), and the configured command line does not hold exactly one command that runs it |
| `model_flag_unsupported` / `effort_flag_unsupported` | `--model`/`--effort` passed for a kind whose template declares no syntax for it |
| `system_prompt_unsupported` | a non-inherit `--system-prompt-mode` passed for a kind whose template declares no system-prompt syntax |
| `invalid_effort` | value outside the template's declared allowed list |
| `invalid_params` | bad `cwd`, or `new_workspace` combined with `area_id`/`workspace_id` |
| `not_found` | target workspace or area doesn't resolve |
| `caller_surface_not_found` | `--delegated` received a stale `C11_PANEL_ID`; refresh it to a live caller panel UUID and retry |
| `prompt_staging_failed` | the private prompt copy could not be created |
| `main_thread_timeout` | main admission or commit exceeded the launch deadline |

A conflicting `--prompt`/`--prompt-file` pair is rejected CLI-side before the
socket call. A launch binary that can't be found is a **warning**, not an
error — the app-process PATH is poorer than the login-shell PATH a panel
actually gets, so the result carries `"warnings": ["binary '<x>' not found …"]`
and the launch proceeds (a truly missing binary shows the shell error in the
panel). A linked-worktree cwd is also reported once in this string-only
warnings array and as a structured `warning_details` entry with code
`linked_worktree_cwd`. The CLI prints the coded warning once to stderr in both
human and `--json` modes while the launch proceeds.

## Launch templates

The per-kind launch facts are **data on the agent manifest**
(`Sources/AgentManifest.swift` → `LaunchTemplate`), not code at call sites:

```swift
struct AgentLaunchTemplate {
    let modelArg: AgentLaunchArgStyle?   // how "--model <id>" renders for this CLI
    let effortArg: AgentLaunchArgStyle?  // how "--effort <tier>" renders
    let effortValues: [String]           // non-empty → validated early
    let promptDelivery: AgentPromptDelivery  // .positional | .flag(String) | .postBoot
    let systemPromptArg: AgentSystemPromptArg?  // append/replace flags, or nil (no axis)
}
enum AgentLaunchArgStyle {
    case flag(String)       // "--model" → `--model <v>`
    case configKV(String)   // "model_reasoning_effort" → `-c k=<v>`
    case env(String)        // "C11_DSH_MODEL" → `C11_DSH_MODEL=<v>` before the command
}
struct AgentSystemPromptArg {
    let appendFlag: String?   // append mode → `<appendFlag> '<text>'`
    let replaceFlag: String?  // replace mode → `<replaceFlag> '<text>'` (empty allowed)
}
```

### Built-in seeds

| kind | model | effort | effort values | system prompt | prompt |
|---|---|---|---|---|---|
| `claude-code` | `--model` | `--effort` | low, medium, high, xhigh, max | `--append-system-prompt` / `--system-prompt` | positional |
| `codex` | `--model` | `-c model_reasoning_effort=` | (pass-through) | — | positional |
| `grok` | `--model` | — | | — | positional |
| `kimi` | `--model` | — | | — | post-boot |
| `opencode` | `--model` (provider/model) | — | | — | `--prompt` (bare TUI) |
| `github-copilot` | `--model` | — | | — | post-boot |
| `pi` | `--model` | `--thinking` | off, minimal, low, medium, high, xhigh | — | positional |
| `omp` | `--model` | `--thinking` | off, minimal, low, medium, high, xhigh | — | positional |
| `dsh` | `C11_DSH_MODEL=` (provider/model) | — | | — | `C11_AGENT_PROMPT=` |

The system-prompt axis is claude-code-only in v1 (other harnesses map to their
equivalent flag in a later phase, the same way effort was staged); a non-inherit
system-prompt request for a kind with `—` errors `system_prompt_unsupported`.

Notes: opencode's prompt goes through `--prompt` **because** its factory
command is the bare interactive TUI, whose only positional is `[project]` — a
path, not a message. An operator who reconfigures the base command to the
one-shot `opencode run` form owns the delivery consequences. kimi's
`--thinking` is boolean, not tiered, so it is not mapped to `--effort`.

### Custom kinds

A kebab-case kind that is not built-in resolves its template from
`~/.config/c11/agents/<kind>.json`:

```json
{
  "command": "aider --yes-always",
  "modelFlag": "--model",
  "effortFlag": null,
  "effortValues": [],
  "promptDelivery": "post-boot",
  "env": { "AIDER_ANALYTICS": "false" }
}
```

Only `command` is required. This file is the launch-template subset of the
planned runtime agent manifest (`docs/agent-registry-design.md` §7); when full
TOML manifests land, they subsume it. Custom kinds get env identity + metadata
stamping like built-ins (`terminal_type` = the kind), but no branded chip, no
detection, no resume.

## Socket method

CLI `launch-agent` is a thin client over one v2 method, `agent.launch`:

```json
{ "method": "agent.launch",
  "params": { "type": "codex", "model": "gpt-5.2", "effort": "high",
              "system_prompt_mode": "append", "system_prompt": "…",
              "task": "sekhem-42", "prompt": "…", "title": "…",
              "area_id": "<uuid>" | "workspace_id": "<uuid>" | "new_workspace": true,
              "cwd": "/path", "env": {"K": "V"} } }
```

`system_prompt_mode` ∈ `inherit | append | replace` gates the axis;
`system_prompt` carries the text (empty allowed on `replace` = blank slate). An
unparseable mode is treated as no override; the planner is the single validation
authority (it emits `system_prompt_unsupported` for a non-inherit mode on a kind
with no axis).

`area_id`/`workspace_id` take UUIDs — the CLI resolves `area:N`/`workspace:N`
short refs client-side before sending, and direct socket callers must do the
same (resolve via `system.tree` or `c11 identify`).

The handler performs resolution, panel creation, env injection, metadata
stamping, and command typing **atomically server-side** — a caller never has to
sequence create → stamp → send itself. Response is the JSON object above;
`config_source` is the matched `.c11/agents.json` path or null; that file supplies
only agent kind, model and effort, never the base command, environment or prompts.
The response adds `ignored_project_fields` when nonempty: a best-effort list of
decoded fields c11 ignored for the selected agent. It lists nonempty command,
environment and initial-prompt fields, non-nil system prompts, and nonempty
rejected model/effort values. Unknown keys and undecodable values are not listed.
Follows the socket threading policy (parse/validate off-main; UI mutation
scheduled on main) and the no-focus-steal policy.

## Relationship to existing commands

- `c11 default-agent launch` — still "launch the operator's default." Its
  `--in-panel` rail resolves project config from explicit `--cwd` or the
  target panel's cwd, never the GUI app process cwd. Internally both share
  `DefaultAgentResolver` + `DefaultAgentLaunchComposition`.
- The A button — unchanged; same resolver, same stamping.
- `$C11_DEFAULT_AGENT_LAUNCH` — unchanged; the per-shell export still reflects
  the operator's default agent only.

## Consumers

First consumer: Sekhem Prime's provider/harness selector — deck knobs choose
`{type, model, effort}`, Sweep A shells out to
`c11 launch-agent --type … --model … --effort … --new-workspace --json` and
tracks the returned refs.
