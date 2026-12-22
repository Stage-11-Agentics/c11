# c11 agent notes

`AGENTS.md` is the only instruction file; every harness (Claude Code, Codex, Grok, …) reads it. There is no `CLAUDE.md`. Project rules belong here, not in one harness's memory.

Mission, current state and next steps for each c11 workspace: `C11.md`.

This tree is **c11 2.0**, the line that was c11h until 2026-11-13 (`C11.md`, Decisions 1-3). Every name it uses is c11's; the old c11h names survive only as hidden aliases and in the migration (`docs/c11-2.0-identity.md`).

## Mission

c11 is a macOS command center for the operator:agent pair. Terminals, browsers, and markdown panels composed in one window: addressable, scriptable, held in one field of view while many agents work in parallel. It embeds Ghostty as the terminal engine and treats the workspace as the atom of work.

**Who it's for.** The operator running eight, thirty, two hundred agents at once, tired of `cmd-tab` roulette across a screen of terminal windows. Not less work, just enough shape that the whole orchestra stays legible while the agents drive.

**What that implies for this codebase.** Every panel has a handle. Every handle is scriptable from outside the process. The CLI and socket exist so agents compose their own environment without the operator in the loop for routine moves.

### Host and primitive, never configurator

c11 provides workspaces, areas, panels, a socket, a CLI, and a metadata seam, all scoped to its own runtime. The operator's tenant config (`~/.claude/settings.json`, `~/.codex/*`, `~/.kimi/*`, shell rc files) is off-limits: c11 never installs hooks, persists configuration, or injects behavior into a TUI's on-disk state. `c11 install <tui>` stays rejected, consent prompts or not.

The one exception is the **session-resume wrappers** in `Resources/bin/` (`claude` is the reference; `codex`, `grok`, `opencode`, `pi`, `copilot`, `omp`, `dsh` follow it). A wrapper must:

- be prepended to PATH only inside c11 terminals (gated on a live socket plus `CMUX_SURFACE_ID`, the legacy name every wrapper still reads; a residual to rename);
- write nothing outside c11's own runtime (`/tmp` is fine, `~/.claude/` and friends are not);
- capture only what resume needs (session id, `terminal_type`, lifecycle status where the TUI exposes it);
- fall through to the real binary unchanged outside c11 or when the socket is unreachable.

The same wrapper may attach optional lifecycle or attention observations that the journal already allows. Delivery is best-effort: a dead socket may spool or drop an observation, and the agent is never held for an answer. `PermissionRequest` is observe-only. The wrapper still does not write tenant config, store a tool body, prompt, answer, or permission decision, or broaden trust. Upstream's blocking `hooks feed` `PermissionRequest` bridge is outside this exception.

A wrapper may also load a bundled c11 extension or plugin into that one process by launch flag, never through tenant config, to report the agent's prompt cache use (request times, provider and model ids, token counts, never text) through `agent.prompt_cache.report`, fire-and-forget with a timeout.

A wrapper may also pass a short, factual per-launch note to its agent by that harness's own flag (Claude `--append-system-prompt`, Codex `-c developer_instructions`, Grok `--rules`, and the like), writing no file: the build's version, run `c11 guide` first, and a command missing from that guide doesn't exist in this build. The wrapper never overrides a flag the operator passed and never switches off an installed skill. (Atin, 2026-11-01 09:24, C11H-35.) dsh has no flag that carries text, so its bundled plugin adds the note.

The dsh wrapper may load a bundled plugin by `--patch` that gives a `dsh web` process a line prompt in its own terminal: it submits typed lines to the one session bound to that panel, prints that session's committed output, and withholds the sign-in token from the screen. It answers no approval or question, stores nothing, and stays off for any profile that has its own terminal UI. For a server started with `--port 0` the wrapper also points dsh's per-server storage (scheduled tasks, the web page's workspace list) at a folder named by the session under c11's runtime folder, because dsh runs a scheduled task once in every server that shares it. (`docs/dsh-native-coverage-plan.md`.)

The Claude wrapper may add a bundled mailbox bridge through the same per-launch `--settings` hooks file, only when the launch opts in with `C11_CLAUDE_NATIVE_MAIL=1`. It is off by default because Claude wraps every inbox turn in its own peer-permission notice; Claude mail otherwise uses the typed doorbell and the Stop drain. An async SessionStart hook subscribes to c11's native mailbox stream and sends the panel's waiting mail (the app composes it) to Claude's own session inbox socket, while idle. Its session token and the mail text stay in process memory. The bridge may inspect new records in that bound session's transcript to confirm the text arrived; it never stores or forwards transcript contents. The app claims the mail on that confirmation; the bridge does not claim mail, change inbound permissions, or expose tools. Missing support, a rejected connection, or no confirmation within two seconds leaves the existing typed doorbell as the fallback. The bridge retires with its Claude process or subscription; it writes no tenant configuration and adds no MCP server or channel consent prompt.

The Grok wrapper may launch an interactive Grok with Grok's own `--leader --leader-socket` flags on a c11-owned socket in the per-user temp directory, and start a bundled `c11 grok-mailbox` sidecar that sends only the doorbell invitation to the bound session through that leader's ACP interface, while idle. It reads Grok's session registry to refuse delivery unless the TUI holds only the bound session, and confirms the invitation from the leader's own echo; it stores and forwards nothing. It does not claim mail or answer permission prompts. The operator's own leader or sandbox flags, a Grok without `--leader`, a refusal, or no confirmation within two seconds leaves the typed doorbell. The wrapper stops that leader when its Grok exits; it writes no tenant configuration.

Outside that bounded wrapper exception, lifecycle remains agent-reported: agents that read the c11 skill call `c11 set-metadata` / `c11 set-status` for the state they own. The wrapper contributes only optional, allowlisted observations at launch; it does not install or configure hooks in a tenant's environment.

## Vocabulary

**window → workspace → area → panel.** An area is a split region; a panel is a terminal, browser, or markdown viewer inside it; a sidebar entry is a workspace, never a panel. The Tab key and the tmux-compat names are not the c11 panel. Use these words everywhere. Old names (commands, flags, refs, socket methods, env vars, JSON keys) keep working as hidden aliases that never appear in help, skills, or docs.

- Say **workspace**, never "room", in c11 copy.
- In UI copy, CLI output and JSON labels, the human is **the operator**, never "you" or a name.
- Ghostty-facing code keeps Ghostty's names (`TerminalSurface`, `GhosttySurfaceScrollView`, `ghostty_surface_*`), as do the tmux-compat commands (`--pane`, `--surface`).
- **c11, never cmux.** Residual `cmux`/`CMUX`/`cmuxterm` in this tree is a bug to rename, except lineage talk and the deliberate `cmux` CLI compat alias. Write `C11_*` env vars, never `CMUX_*`. Rename as you touch files; a tree-wide sweep needs Atin's go.
- Short name **c11**; formal long name **c11 terminal multiplexer** for first references in press, docs landing pages, legal copy.
- Theme copy: **c11 theme** and **Light/Dark theme slots**. "Chrome theme" is internal only, to disambiguate from Ghostty terminal themes.

## Quick commands

```bash
./scripts/remote-build.sh --tag <slug>                       # tagged Debug app, built on the build host, no launch
./scripts/remote-build.sh --tag <slug> --mode test -- -only-testing:c11LogicTests/<Class>
./scripts/launch-tagged-automation.sh <tag> --qa fresh       # launch on an authorized machine, dialogs off
scripts/sandbox-up.sh <run-id> <tagged.app>                  # guest for clicks, drags, tests_v2
scripts/sync-installed-skills.sh [name]                      # after ANY skill source edit
```

Never `open` an untagged `c11 DEV.app`. Full build workflow and remote variants: `skills/c11-hotload/SKILL.md`. Release: `skills/release/SKILL.md` (`/release`).

## Repo, release state, autonomy

- c11 lives on **GitHub**, an exception to Stage 11's Forgejo default, in one public repo: `Stage-11-Agentics/c11`. Development happens on its `main` through normal PRs. `origin` is that repo; `upstream` is `manaflow-ai/cmux`, fetch-only. Only `origin` tags mean anything; prune cmux tags that leak in. The private development repo, `Stage-11-Agentics/c11h`, is archived read-only (2026-11-28) and keeps the commit-by-commit history through `f347310f`; public `main` carries that work as squashed syncs. A `#n` cited beside a `C11H-<n>` id, or in a doc dated 2026-10-31 to 2026-11-28, is usually that repo's PR, not this one's.
- **Operations material lives in `c11-ops`**, the private Forgejo repo checked out beside this one: run notes, review prompts, evidence, and the private terms list `public-tree-terms.txt`. None of it enters this tree.
- **Commit messages and PR bodies are public text.** They meet the bar `scripts/check-public-tree.py --strict` applies to files: no Stage 11 hosts, tailnet names or addresses, home paths, or client or people names.
- **c11 is publicly released with live users** (2.0.3), and releases reach them through c11's Sparkle feed and Homebrew cask. Cutting a release, tags, the appcast, Homebrew, or anything else users receive needs Atin's named approval. PRs to `main` follow normal review and merge.
- **Check content, not topology.** Releases are tagged on the tested `release/*` head and merged back into `main` afterwards, hotfixes branch from a tag, and older reconciles were cherry-picks, so `main` and a shipped tag can differ in either direction and `merge-base --is-ancestor` misleads. An unmerged branch says nothing about whether its code is on `main`. Before fixing a bug found by reading `main`, or claiming code is absent from a ref, compare content: `git grep <symbol> <ref>`, `git diff <tag> main -- <path>`.
- Text-only README and AGENTS.md edits go straight to `main`; everything else goes through a PR. Atin authors most PRs: check `gh pr view <n> --json author` before naming anyone else.
- **README.md is Atin's voiced document, not a feature list.** Agents may fix facts and vocabulary in place and add lines written in its voice. Rewriting, restructuring, replacing or cutting sections needs Atin's sign-off on the exact diff first, even when a ticket says "rewrite" or "refresh" the README: show him the diff and wait. Feature inventories belong in `CHANGELOG.md`. (#583 replaced the whole README with a feature list for 1.0 and had to be reverted in #614.)
- A PR with merge conflicts gets **no** `pull_request` CI. A missing `workflow-guard-tests` check means rebase onto `origin/main`.
- CI runs no eslint (`web-typecheck` is tsc only). Green CI on a lint-dependency bump proves nothing; run `bun run lint` locally.
- Drawbridge (`TRIAGE_POLICY.md`, issue and PR triage) is disabled on c11. Turning it back on, or live, is Atin's call.
- The app icon's source art (`design/c11mux-lattice-icon-source.png`, from `gregorovitch/art/`) is public by Atin's authorization. No other Gregorovitch art enters this repo without asking.

## Hard lines for agents

These hold for every seat, in every harness, on every machine.

- **Never install or restart the operator's running c11 without his go for that install.** That includes quitting it, or anything that relaunches it, because one restart interrupts every agent working inside it. Building, tagged builds and guests are always fine. After a merge, report "merged, not installed".
- **Never `pkill` or `killall`.** Stop a process only by the PID you captured (`cmd & pid=$!`) or one a checked `pgrep -x` returned, and prefer `timeout N cmd` so nothing needs killing. BSD `pkill` stops reading options at the first pattern, so a trailing `-n` becomes a second pattern; one such slip ended eight live terminals.
- **Nothing waits on the operator clicking or viewing.** If something an agent starts only works once it is on screen, file it as a high-severity bug and find another way meanwhile. Never present "click X" as a routine ask.
- **A delete never runs inside `sh -c`, `bash -c` or a compound command.** The harness can't check it, so the seat stalls on a permission prompt nobody watches. Run each delete as a plain command of its own, and put this line in every subagent's brief.
- **Mutation proofs commit first.** Commit the real work, apply the mutation, run, then restore with `git checkout HEAD -- <files>`. Never stash around a mutation run. In Swift, disable code with `if true { return }`, never a bare `return` line before an expression, which parses as `return <expr>` and still runs it.
- **A merge is gated by its checks' exit codes.** Chain each check and the merge with `&&`, and never pipe a check into `tail` or `head` inside the chain, because a pipeline reports the last command's status. Printing a check's output is not a gate.

## Lineage

tmux → [cmux](https://github.com/manaflow-ai/cmux) → c11. cmux (manaflow-ai) gave us the Ghostty embed, the browser substrate, and the CLI shape; [Bonsplit](https://github.com/almonk/bonsplit) (almonk, forked in `vendor/bonsplit/`) gave us the panel and split chrome. c11 adds the operator:agent primitives: markdown panels, addressable handles, the skill system, agent-written sidebar telemetry.

- **Pull freely.** Cherry-pick or merge upstream fixes cleanly with original authorship, so provenance stays obvious (`upstream-triage` skill). Divergence is deliberate; don't push for a resync.
- **Never write upstream.** No push, branch, issue, or PR against `manaflow-ai/*`. If a c11 fix would help cmux, tell Atin in one line.
- **Keep inherited features.** Removing something cmux shipped defaults to keep-and-adapt; cmux migrants may rely on it.

## The skill is the contract

c11's value to an agent is `skills/c11/SKILL.md` and its peers (`c11-browser`, `c11-markdown`, `c11-fanout`, `c11-computer-use`, `c11-hotload`, `release`). The bar: an agent that read the skill drives a whole c11 session (spawn, dissolve, report, recover) without the operator stepping in. **A change to the CLI, socket protocol, metadata schema, or panel model is incomplete until the skill matches it.**

**Syncing the installed copy is part of the edit (HARD RULE).** c11 installs skills as one-time copies in every agent harness's skills folder (`~/.claude/skills/<name>/`, `~/.codex/skills/<name>/`, `~/.pi/agent/skills/<name>/`, …; stamped `.c11-skill.json`) and never tracks the repo afterward. The sync script refreshes every harness copy that exists. Editing or committing a skill under `skills/` changes nothing an agent loads. For any skill in `skills/MANIFEST.json`, the edit is done only after `scripts/sync-installed-skills.sh [name]` and a check of the live copy.

**Installing a build includes its skills.** Whoever installs a build on a node runs `scripts/sync-installed-skills.sh` from a checkout at that build's exact commit, in the same session, and checks one live copy's `.c11-skill.json` commit; the app and the skill agents read must describe the same build. Never sync from a checkout that is behind or on a branch. (Atin, 2026-11-13.)

**The skill installer stays harness-neutral.** Duplicates it causes are fixed on the operator's side, never in the installer.

**A build that ships a bundled helper adds its signed hash on main.** Whoever installs a c11h h-build, or publishes a c11 release, adds the signed helper's SHA-256 (from that build's signed app: its `hc-pin.json`, the helper hashed to match) with its version, build number and commit to `HCCoreBinary.shippedHelperSHA256` on main, in a PR the same day. A Developer ID-signed c11 admits our team's helper by its signature; the hash list is what a build with no team (Debug, ad hoc, every guest) or another team relies on, and without the hash such a build refuses that build's cores as `foreign_build` (C11H-394).

To validate what the operator actually sees, load `c11-computer-use`. Socket and CLI checks prove state, not UI.

## Lattice tickets

Non-trivial tickets run through **`lattice-hosted-orchestrator`**, because the c11 board is hosted (`stage11/c11`, ids `C11-<n>`, on a private server; `lattice remote status` shows the binding). `stage11/c11h` is the read-only history board: a `C11H-<n>` id in a commit or doc resolves there, and its open tickets moved to `stage11/c11` with new ids and the tag `from-c11h`. The legacy `lattice-orchestrator` skill no longer ships with c11 (Stage 11's workflow skills moved to Hangar, 2026-11-22); don't use it for c11 tickets. It runs one owner per ticket in its own worktree, independent review, runtime proof, a Merge Captain, terminal audit. c11 tickets earn it: typing-latency hot paths, tagged builds, localization passes, and submodule state that must not bleed between parallel work. Inline is fine for one-line edits, mechanical changes with no review surface, or when Atin says "just do it." `.lattice/` is a read-only cache of the hosted board and is gitignored; write the board only through the `lattice` CLI. The build host admits three fleet builds at once (slots 3-5) beside the poller's slot 1; owner gates beyond that queue.

## Builds

- **Build on the build host.** `remote-build.sh` ships the exact parent and submodule commits plus your dirty files, builds there, and retrieves the app and logs under `build-remote/`; it runs no local xcodebuild. Delegators and headless runs build and test only this way. The build host is `--host`, else `C11_REMOTE_HOST`, else that key in `~/.config/c11/dev-hosts` (private, `KEY=value` lines; it also holds `C11_SANDBOX_HOST` and `C11_SIGNING_HOST`); a script with none set names the variable and exits 2. In the c11 1.0 run, packaged-app validation and computer use happen on the build host; the laptop receives the app but doesn't launch it.
- **Admission is mandatory.** The build host reserves slot 1 for the PR Swift poller; owner gates and every other build-host build share three fleet lanes, slots 3-5, so one poller build and three fleet builds may overlap. `scripts/atlas_build_slots.py` has no load gate; it appends one row per admitted build, including one ended by SIGTERM or SIGINT, and one per new tag the floor refuses (`reason: tag_floor`, no `admitted`), to `admission.jsonl` in the build host's remote build folder (tag, slot, queued, admitted and finished times, wait and build seconds, one-minute load at admission and finish). Each build runs its requester's copy of the script, so older copies (c11's, the installed poller's, branches not yet on this main) run beside it: slot 2 is the lane older copies use, alone, and after one-minute load stays above 40 for 60 s they take slots 1 and 2 together. Current builds never take slot 2, and start only while fewer than three of slots 2-5 are held, so an older build on slot 2 counts toward the three. The only way past three is an older build taking slot 2 while three current builds run (four, until c11 adopts the change). Same-tag requests serialize. The poller keeps slot 1 when the fleet lanes are occupied; feature heads yield to a running sandbox guest; `release/*` heads bypass guest yielding while retaining slot and load rules. Any build-host build outside `remote-build.sh` must be coordinated with its slots. The laptop is one build at a time through `scripts/with-build-lock.sh` (`/tmp/c11-build.lock`, kept there so every worktree's copy excludes the others; created 0700, a lock folder another user owns is refused; dead-owner takeover, exit 75 after 90 min), which every `reload*.sh` and `test-unit*.sh` uses. Never call `xcodebuild` bare: `scripts/with-build-lock.sh xcodebuild …`. `C11_BUILD_LOCK=0` is for single-tenant CI runners only. Uncontrolled parallel builds hit load 250 on 2026-09-11.
- **The laptop does small loops only:** incremental builds and narrowed `-only-testing` slices, one at a time. Full suites go to the build host or CI.
- **One build-host tag per seat, reused.** A tag is a build cache: about 4.7 GB, and a rebuild on a warm tag takes seconds to two minutes where a fresh tag takes about five. Per-attempt tags filled the build host on 2026-10-08. The seat that completes a ticket prunes its tags (`skills/c11-hotload/SKILL.md`, Tag hygiene).
- **A new tag needs room.** `remote-build.sh` refuses (exit 73, before anything is copied) a tag with no build folder on the build host while free space there is under the floor (`FLOOR_GIB`, 30) plus a 10 GiB margin for it and for each other new tag whose first build is running now (a tag folder born in the last two hours whose admission lock is held, with no finished build since). The refusal lists the tags that could be pruned, with their sizes and last admission, and writes one `admission.jsonl` row; a warm tag always builds and nothing is deleted for you. Prune a finished tag or reuse one. For a deliberate case (every release cut is a new tag), `C11_BUILD_HOST_FLOOR_GIB=<GiB>` replaces the floor for that build and is logged to `~/.local/state/c11/build-host-floor-overrides.log` (C11H-368).
- **PR CI stays cheap.** The runbook is `docs/c11-ci.md`; what every seat needs:
  - PR CI compiles no Swift: `ci.yml` runs workflow guards, agent-runtime checks, remote-daemon tests and web typecheck.
  - `workflow-guard-tests` is the required check on main. It judges all four and always reports; a docs-only PR passes in under a minute.
  - `c11/pr-swift` is the advisory build-host gate: a compile plus the full `c11LogicTests` suite, posted by the build host's poller, never a required check.
  - The hourly main backstop is `CI main (macOS)` (`ci-hourly.yml`): it tests main's tip and posts a commit status of that name on a pass.
  - The full detail is in `docs/c11-ci.md`: enabled and disabled workflows, runners, the poller's verdict rules, the build-host backstop `c11/main-atlas`, release-head reuse, `scripts/host-test-quarantine.tsv` and CI timing.
- **Landing gate.** Require fresh review and cheap checks at the exact PR head after merging current `origin/main`; `remote-build.sh` on the build host gates every Swift/native change. The poller rebuilds once from a clean cache after a quick linker or CodeSign failure and waits at most 10 minutes in all for guests, however many come and go. When `c11/pr-swift` still cannot post, the gate is the owner's full `c11LogicTests` run at the exact head, whose `build.log` and `result.json` the lead reads (`docs/c11-pr-swift-poller.md`). Docs-only changes are exempt only when no Swift, native workflow, script, project, submodule, test, or build input changes. Main's ruleset requires `workflow-guard-tests` but lets admin logins bypass it, and every agent merges as an admin, so GitHub will not stop an early merge: merge only after that check passes at the exact head, and never with `--admin`. After merge, a red main backstop is fixed forward. What each check runs and reports: `docs/c11-ci.md`.
- **Shareable at all times.** `scripts/check-shareable.py` flags Atin's home paths, machine names, tailnet, private Stage 11 hosts and build-host folders in what the app ships and in its guides, and it **blocks** (Atin, 2026-11-03). `remote-build.sh` and `.githooks/pre-push` run it through `scripts/shareable-gate.sh`, which also runs `scripts/check-public-tree.py --strict --allow-pending` (the 2.0 public-tree bar: client names from `c11-ops/public-tree-terms.txt` beside the repo, machine names; it says when it found no terms file; C11H-337); the GitHub Actions workflow `c11-shareable.yml` (Linux, on every PR and push to main) runs both checks too, the public-tree one without the private terms file, which only the local gates read. A deliberate match is one whole line in `scripts/shareable-allowlist.txt` with its reason. For a known false alarm on a local gate only, `C11_SHAREABLE_OVERRIDE='<why>'` proceeds and is logged to `~/.local/state/c11/shareable-overrides.log`; CI takes no override. (C11.md, 2026-11-02; C11H-130.)
- **QA launches suppress the startup dialogs.** A bare launch can block on the Agent Skills sheet, the "Resume previous session?" picker, and the "Turn on notifications for c11" sheet. `launch-tagged-automation.sh --qa [fresh|resume]` sets `C11_QA_LAUNCH`; `reload.sh --tag` does not. Both `fresh` and `resume` suppress those dialogs; unset leaves them. The flag is read per launch and never persisted. Policy: `Sources/QALaunchPolicy.swift`.
- **A fresh worktree needs its submodules** before any build: `git submodule update --init --recursive ghostty vendor/bonsplit`. Dirty submodules are refused by the remote route; commit and pin them first. For a local build, link the SHA-keyed GhosttyKit cache too (the build scripts repair a stale link):

  ```bash
  ln -s "${CMUX_GHOSTTYKIT_CACHE_DIR:-$HOME/.cache/cmux/ghosttykit}/$(git -C ghostty rev-parse HEAD)/GhosttyKit.xcframework" GhosttyKit.xcframework
  ```

- **Removing a worktree with submodules:** plain `git worktree remove` refuses it; `git worktree remove --force <path>` removes it, ignored files such as `build-remote/` included, so save the logs you need first. Never `git submodule deinit` there: the repository config is shared, so it unregisters `ghostty` and `vendor/bonsplit` for every checkout. If one already ran, `git submodule init ghostty vendor/bonsplit` in any checkout restores it (C11H-388, 2026-11-17).

## Testing

- **`c11-logic`** (`c11LogicTests`): logic only, no host app. Use it for Mailbox, Theme, workspace snapshots, the health parser, CLI runtime, persistence, parsers. `ci-hourly.yml` uses three parallel workers; `remote-build.sh --mode test` uses eight when all selectors target `c11LogicTests`, and `scripts/test-unit-local.sh` accepts `C11_TEST_PARALLEL_WORKERS` to enable parallel testing (the remote route sets eight). The build host's poller runs the full suite on eight workers and reads its verdict from xcresult; a passing summary must report at least one executed test, and zero executed tests fail. Interactive work on the laptop may also run a narrowed local slice under the lock (`-project GhosttyTabs.xcodeproj -scheme c11-logic -destination platform=macOS test -only-testing:c11LogicTests/<Class>`). The first run after a clean checkout builds the whole app. Building `c11-unit` or `c11-ci` without the `test` action only compiles. Tests that construct a `Workspace`/`TabManager` crash the bare runner locally (`NSApp` is nil) and pass in CI; narrow to pure-logic classes and let CI cover those.
- **`c11-unit`** (`c11Tests`): host-required; spawns a DEV.app that beachballs for about 22 s. Locally, only through `scripts/test-unit-local.sh`, which isolates the socket from your running c11 and runs both test targets.
- **Host-app lane:** `scripts/c11-host-tests.py` runs the full `c11Tests` suite on main's tip in a disposable `c11-ht-*` guest that carries the build host's Xcode, from a build-host LaunchAgent every 30 minutes when main moved past docs. Never a merge gate; a red run opens or comments on a `host-tests-red` Lattice ticket. An owner's `sandbox-up.sh` preempts its guest within 30 s. `docs/c11-host-tests-lane.md`.
- **DeepSeek Harness lane:** `scripts/c11-dsh-lane.py` tries each new `dsh` release with main's app in a disposable `c11-ht-dsh-*` guest, on a scripted model, from a build-host LaunchAgent. Never a merge gate; red opens or comments on a `dsh-lane-red` ticket. It imports the host-app lane's guest code, so run both lanes' tests after changing `scripts/c11-host-tests.py`. dsh never runs on a host. New checks go in `scripts/fixtures/dsh-guest-checks.py`. `docs/c11-dsh-lane.md`.
- **Build-host perf lane:** `scripts/c11-perf-lane.py` runs two command-search benchmarks and the 64-agent fleet document benchmark from `c11LogicTests` and one corpus bridge benchmark from `c11Tests` on the current main tip once an hour through a LaunchAgent on the build host. It uses a separate checkout and DerivedData, enters the shared fleet build slot, and appends one JSONL row per benchmark to `~/c11-perf-lane/records/perf.jsonl`. It sets `C11_PERF_LANE=1`, posts no status, and never gates main. Setup, health, manual run and teardown are in `docs/c11-perf-lane.md`.
- **A test that proves an object is freed makes it inside `autoreleasepool { }`.** AppKit autoreleases a new `WKWebView` (and other views) while making it, so one made in the test method's own pool lives until the test returns and looks exactly like a leak (C11H-390, where it sent the owner after a second retainer that did not exist).
- A hung `c11LogicTests` or `c11Tests` case fails at 60 seconds and the suite continues. CI, `scripts/test-unit-local.sh` (including `remote-build.sh --mode test`), and `scripts/test-unit.sh` pass `-test-timeouts-enabled YES` with a 60-second default and maximum allowance. XCTest rounds allowances up to a minute, so 60 seconds is the effective bound.
- **"The test runner exited with code 5" (or 6)** is a crash inside the test process. Ghostty's in-process crash handler catches it and exits with the Mach exception type: 5 for `abort()` (a freed `unowned` reference), 6 for a trap (`fatalError`, a force unwrap, a precondition, an isolation check such as `Workspace.deinit` off main). No `.ips` report is written, XCTest blames whichever test was running, and the next test process that starts Ghostty writes the dump to `~/.local/state/ghostty/crash/` on the machine that ran it. Test closures installed on an object that can outlive the test (a `Workspace` an unstructured task holds) capture weakly, and an async teardown block never captures what owns a `Workspace`: XCTest frees its captures off main, sometimes during the next test (`HCTeardownHold`, C11H-346).
- **`tests_v2/`** (plain `python3` socket scripts, not pytest): live runs only through `scripts/sandbox-tests-v2.sh` in a `sandbox-up.sh` guest, never against the operator's session.
- **There is no UI/e2e workflow.** Visible behavior is validated with `c11-computer-use`; clicks, drags, and app activation run in a sandbox guest, never on the operator's session. The Tart host (`C11_SANDBOX_HOST`) has two guest slots, shared by every run on the machine, and only the primary golden image is provisioned (C11-373): check before relying on the second slot.
- **Tests are light and fast: a merge-gate test run takes at most 30 seconds,** not counting compile. A run that goes over is killed, and its slow tests are cut or removed, never waited on. Guest proof checks aim for 30 seconds under a watchdog; one that truly needs longer moves to a scheduled or post-merge job rather than being deleted.
- **Host tests never signal or quit real processes, or launch an app.** On the build host or the laptop, a test of quitting, killing or signalling runs against fake shims only; the live behaviour is proven in a sandbox guest. No `.app` bundle runs on a host, so host-app test classes only compile there. `remote-build.sh --mode test` runs `c11LogicTests` only, including when no `-only-testing` is given, and refuses a `c11Tests` or `c11UITests` selector before anything ships. The CLI against a disposable socket is fine. A mutation test that widened a quit filter to `/` and ran live killed every process on the build host, including other runs' agents (2026-10-31).
- `build-for-testing` proves the tests link, not that they pass. Don't report a fix verified off it, and parse logs for `** TEST SUCCEEDED/FAILED **` rather than trusting a trailing `grep`'s exit code.
- **Window, view, event, or IME code:** iterate with a tagged build; tests go to the build host or CI.

**Test quality.** Tests exercise runtime behavior through executable paths (unit, integration, CLI). No tests that grep source text, signatures, or AST shape, and none that read `Info.plist`, `project.pbxproj`, `.xcconfig`, or source files to assert a key exists; verify the built bundle or the behavior instead. If behavior can't be reached yet, add a small runtime seam first. If no meaningful test is practical, skip it and say so.

## Socket policies

**Threading.** Never `DispatchQueue.main.sync` on high-frequency telemetry (`report_*`, `ports_kick`, status/progress/log/metadata). Parse, validate, and coalesce off-main; hop to main with `async` only for the minimal mutation. Commands that manipulate AppKit/Ghostty state (focus, select, open, close, send key/input, exact snapshot queries) may run on main. New socket commands default to off-main; main-thread execution needs a comment explaining why.

**Focus.** Socket/CLI commands never activate c11 or raise a window. Agents cannot change any window's selected workspace: the selection setter returns `workspace_switch_blocked`, with no setting or override. `panel.focus` / `area.focus` update their target workspace's local focus, including hidden workspaces. Background creation, sends, browser automation and metadata remain allowed. Operator sidebar, shortcut, palette, notification, jump, menu and restore paths switch normally. Request focus policy is thread-local and explicitly propagated over main hops; never share a connection-wide or process-wide allowance stack. `workspace.selected` records cause; `workspace.switch_blocked` records target, method and caller panel.

## Pitfalls

- **Typing-latency hot paths.** Read before touching:
  - `WindowTerminalHostView.hitTest()` (`TerminalWindowPortal.swift`) runs on every event, keyboard included. Divider/sidebar/drag routing is gated to pointer events; add nothing outside the `isPointerEvent` guard.
  - `WorkspaceRowView` (`ContentView.swift`, the sidebar row) skips re-evaluation via `Equatable` + `.equatable()`. Don't add `@EnvironmentObject`, `@ObservedObject` (besides `workspace`), or `@Binding` without updating `==`; don't remove `.equatable()` at the `ForEach`; don't read `workspaceManager` or `notificationStore` in the body (use the precomputed `let`s).
  - `TerminalSurface.forceRefresh()` (`GhosttyTerminalView.swift`) runs per keystroke: no allocations, file I/O, or formatting.
  - No app-level display link or manual `ghostty_surface_draw` loop; rely on Ghostty's renderer wakeups.
- **Per-terminal Ghostty cost is the baseline, not the target.** Perf work goes after architectural cost (SwiftUI cascades, Auto Layout, portal binds), reports the two apart, and never hides terminals to dodge it.
- **`dlog` is DEBUG-only** (bonsplit's `DebugEventLog`). Gate every call with `#if DEBUG` (the logging, not the surrounding logic); CI's `build` job compiles Debug, so an ungated call only breaks at release staging.
- **`runModal()` on any agent-reachable path wedges the app.** Socket work runs through `v2MainSync`, so a nested modal loop blocks every terminal until a human clicks (C11-204: 6.8 hours). Fine only right after an operator's menu or button action. Browser modals use `browserPresentModalAlert` (`Sources/Panels/BrowserPanel.swift`).
- **Loops on long-lived threads drain an `autoreleasepool` per iteration.** A thread's root pool drains only at exit, and `leaks` won't flag what it holds. Applies to the socket accept loop, each per-connection `handleClient` thread, the hang-monitor watchdog, and any new one (C11-211: about 3 GB/day).
- **Terminal find overlay** (`PanelSearchOverlay`) mounts from `GhosttySurfaceScrollView` (AppKit portal layer), never from SwiftUI containers like `Sources/Panels/TerminalPanelView.swift`; portal-hosted terminals can sit above SwiftUI during split churn.
- **Custom drag-and-drop UTTypes** are declared in `Resources/Info.plist` under `UTExportedTypeDeclarations`.
- **Submodule commits are pushed to the Stage 11 fork's `main` first**, then the parent pointer. Never commit on a detached HEAD. For `vendor/bonsplit` verify with `merge-base --is-ancestor HEAD origin/main`; for `ghostty`, against `stage11/main` (its `origin` is manaflow-ai).
- **pbxproj edits via the `xcodeproj` gem reformat the whole file.** Review them with `xcodebuild -list`, file-membership counts, and `-showBuildSettings` spot-checks, not line diffs. Don't hand-restore whitespace.
- **A locked screen blocks every new terminal** in every c11 build: panels stay unattached and the ghostty log shows `error initializing surface err=error.OutOfMemory`. It is WindowServer refusing the GPU surface, not memory. Park the work and ask Atin to unlock; queued sends flush on attach. Don't reboot or reset anything.
- **CLI says `Socket not found` while c11 is still running:** the socket file was unlinked under a live listener. Run **Restart CLI Listener** from the command palette (Cmd+Shift+P); it rebinds without touching workspaces or PTYs. `tools/socket-watcher/` and `docs/c11-socket-unlink-diagnostic.md` catch any new unlink source.
- **Attention state stays simple.** A ticket that reaches for launch epochs, crash-durable markers, or transactional launch coordinators to track attention has hit the C11-188 failure signature (`docs/aar-c11-188-attention-loop.md`): stop and escalate.
- **Sidebar analytics are getting dense.** Before stacking more onto the workspace cards, raise a dedicated analytics screen with Atin.
- **`scripts/rebuild.sh` runs `pkill -9 -f c11`: it kills the running c11 and every agent and workspace in it.** Never run it during a live session. To validate CLI changes without bouncing the app, build only the `c11-cli` scheme (`xcodebuild -project GhosttyTabs.xcodeproj -scheme c11-cli -configuration Debug -derivedDataPath <dir> build`) and run the fresh binary against the still-running app; app-side socket changes need an app restart the operator opts into. Worktrees need `git submodule update --init vendor/bonsplit` or the build fails.
- **Portal lifecycle debugging:** `C11_PORTAL_DEBUG=1` logs bind/detach/sync events to `c11-portal.log` in c11's per-user folder, `$(getconf DARWIN_USER_TEMP_DIR)c11` (override with `C11_PORTAL_LOG`; truncated per process). Drive churn with `scripts/repro-c11-18.sh`.
- **Write UserDefaults on main only.** Two `UserDefaults.didChangeNotification` observers run on `.main`, so a write from another queue waits for main; if main is in a sync wait on that queue (Quit's final save), the app deadlocks. C11H-197 hit this on Quit right after a window moved.
- **A rebuilt tagged dev build cannot attach to the hc core an older build of the same tag started:** every terminal stays `Reconnecting` (`hc-diagnostics` shows `connection_lost`). Quit the dev build and stop that tag's own `herdr-core` (its path is inside `c11 DEV <tag>.app`; never another) before relaunching. `scripts/e2e-windows.sh` does this.

## Localization

English plus ja, uk, ko, zh-Hans, zh-Hant, ru, all in `Resources/Localizable.xcstrings`.

- Every user-facing string is localized at the call site: `String(localized: "key.name", defaultValue: "English text")`. No bare literals in `Text()`, `Button()`, alerts, menus, tooltips, or errors.
- Write English only. After adding or changing strings, hand the translation to a sub-agent (one per locale for a large batch).
- Validate with `jq . Resources/Localizable.xcstrings`, not `plutil` (which misparses JSON by extension). Check every interpolation token (`%@`, `%lld`, …) survives in all six locales; a dropped token crashes at format time.
- `scripts/check-localization-catalog.py` (under a second; `c11-shareable.yml` runs it on every PR and push to main) fails when a `String(localized:)` key in `Sources/` or `CLI/` (however the call is split across lines) has no entry, a value is missing or not `translated`, a locale's tokens differ from English's, English doesn't use exactly the call's arguments, or a locale changes a protocol prefix English starts with (`ERROR:`, `relay_busy:`, `input-state:`). `--list-missing` prints the gaps with their `defaultValue` for the translation hand-off. An interpolated `defaultValue` (`\(x)`) becomes `%@` for a `String`, `%lld` for an `Int` in the catalog's English, and an argument used twice still takes its own position (`%3$@`).

## Ghostty and GhosttyKit

Remotes in `ghostty/`: `stage11` = our fork (`Stage-11-Agentics/ghostty`, the only one we push to), `origin` = manaflow-ai (fetch only, never push), `upstream` = ghostty-org. Commit Ghostty changes on a branch, push to `stage11`, then bump the parent pointer. To sync, fetch `origin`, merge into `main`, push `stage11 main`. Fork changes and conflict notes go in `docs/ghostty-fork.md`; keep it current.

- **Main's ghostty pin lands on the fork's `main`.** A pin descends from main's previous pin and is fetchable from the fork. Commits in the archived private repo's history pin commits on the fork's `c11h/*` branches, some of them not on its `main`, so those branches are never deleted. A worktree whose submodules came from `git submodule update --init` names the fork `origin` in `ghostty/`, not `stage11`. (C11 Captain, 2026-11-13, on #271 and #307.)
- **A ghostty bump needs a checksum** in `scripts/ghosttykit-checksums.txt`; before merge, manually dispatch `Build GhosttyKit` against the internal bump branch, wait for the bot checksum commit, refresh PR checks at that head, then run the landing gate. The main backstop run is the post-merge check; red main is fixed forward.
- **Run 2 can stall in `action_required`** because the checksum commit is bot-authored. Approve it:

  ```bash
  for id in $(gh run list --branch <branch> --limit 5 --json databaseId,conclusion --jq '.[] | select(.conclusion=="action_required") | .databaseId'); do
    gh api -X POST repos/Stage-11-Agentics/c11/actions/runs/$id/approve
  done
  ```

- **`GHOSTTY_RELEASE_TOKEN` doesn't exist on this fork.** Workflows publish with `GITHUB_TOKEN` and `permissions: contents: write`; replace the secret in anything copied from upstream.
- **Artifact releases never take the `latest` slot.** Sparkle reads `releases/latest/download/appcast.xml`; an `xcframework-*` or nightly release marked latest 404s the feed and every shipped c11 reports `SUSparkleErrorDomain(2001)`. Publish with `--prerelease --latest=false` (`prerelease: true` / `make_latest: false`). Check: `gh api repos/Stage-11-Agentics/c11/releases/latest --jq .tag_name` prints a `v*` tag.
- **Workflows that commit back** use `ref: ${{ github.head_ref || github.ref_name }}` on `actions/checkout`, or the push fails with exit 128.
