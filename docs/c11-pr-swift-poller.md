# c11 PR Swift poller

Advisory commit status `c11/pr-swift` for open pull requests whose head and base are both `Stage-11-Agentics/c11` (repository id `1212901838`). There is no Actions runner. Fork pull requests are not built. The status is not a required check.

The poller runs as the existing build-host user, the same trust boundary as `remote-build.sh`. It builds in build-host slot 1, which is its alone: seat builds and the main backstop share the fleet lanes, slots 3-5. Pending (`build started`) is posted only after the second revalidation, immediately before exec.

## The gate

Budget: 2 minutes from push to the status. Each attempt runs the installed `c11-pr-gate.py`, never the PR's own copy:

1. **Plan.** It reads the PR's diff against its merge base with `main` and picks one of three modes. `none`: nothing in the change reaches the app, its tests or a script they run, so it passes without a build. `near`: the `c11LogicTests` classes that mention the types and functions the change touches, nearest first within a budget of test time, plus a small smoke set. `full`: the whole logic suite, for project settings, packages, submodules, assets, the quarantine list, shared test helpers, a removed test or build script, a resource no test names, more than 60 app files, every `release/*` head, and anything the planner cannot read.
2. **Build once.** An incremental `build-for-testing` of scheme `c11-ci`, which compiles the app, the CLI, `c11LogicTests` and `c11Tests`.
3. **Test, side by side.** The chosen logic classes on 12 workers, and 13 of the 14 CLI scripts `CI main (macOS)` runs, against the CLI it just built. What failed is run once more, alone: a pass is reported as green with the test named (`passed on retry: X`). A third failing test stops the stage and is red at once, and there is no retry when the result does not name every failure. A listed script that is gone is red, unless the PR drops it from the list too or branched before main had it.
4. **Verdict.** `verdict.json` holds the state, the reason, the stage seconds, and the classes near the change that were left for `main`. No verdict, or an unreadable result bundle after a clean exit, is `error`, never `failure`. Zero executed tests are red.

**What it does not catch,** and where that is caught:

| Not in the PR gate | Caught by |
|---|---|
| A logic test that breaks although it never mentions what changed, or that was over the time budget | `c11/main-atlas` (whole suite, on main's tip, minutes after the merge) and the hourly `CI main (macOS)`. The backstop opens a `main-atlas-red` ticket |
| `tests/test_claude_mailbox_bridge.py`: 50 s, with real two-second deadlines that a loaded host misses | `CI main (macOS)` |
| Any `c11Tests` (host-app) failure. The gate compiles these classes and never runs them, because they launch the app in the build host's own session | `c11/main-atlas`, `CI main (macOS)`, and the host-app lane, which opens `host-tests-red` tickets |

**The tree is kept warm.** With no head waiting, the poller builds `main`'s tip in its own tree, so the next PR compiles only its own change. That build posts nothing and is stopped within 5 seconds of a new head appearing. A tip that fails to build is not tried again, and a stale module empties the cache.

**Sandbox guests do not hold it.** A guest shares the machine with the gate, as it does with seat builds.

**Another project's release does.** The build host is shared, and its reservation tool lets one project hold it (`docs/c11-ci.md`, The build host's reservation). The poller asks right before it starts a gate. While another project holds the host the head stays queued and nothing is posted, so a PR without a `c11/pr-swift` status may be waiting for that: `decisions.jsonl` has a `no-start` with `reason: build-host` and the holder when the wait begins, and one `reserve-wait` with the seconds when it ends. A hold of c11's own lets the gate through. When fewer than 4 cores are free the gate waits 30 seconds at most, then starts. A release that reuses main's result builds nothing and does not ask. A warm build of `main` waits as long as either lasts. A missing or silent tool stops nothing; `gate-start` records the tool's answer as `host`.

**Live on the build host since 2026-10-10** (Atin's GO-LIVE, gh mode). **Maintenance owner: Atin and the Orchestrator fleet.** Nothing in this tree bootstraps the LaunchAgent; the install below is done by hand. `c11-pr-swift-poller.py supervise` exits 2 unless `state/enabled.json` sets `enabled` to true, and exits 2 when the script sits inside the build worktree.

## Install (the build host)

The layout sits outside any other checkout:

| Path | What |
|---|---|
| `<poller-root>/bin/` | `c11-pr-swift-poller.py`, `c11-pr-gate.py` and `atlas_build_slots.py`, copied byte for byte from `origin/main` |
| `<poller-root>/worktree/` | the poller's own clone of c11 with `ghostty` and `vendor/bonsplit` initialized; it builds there |
| `<poller-root>/cache/DerivedData-<key>/` | warm build caches, one per dependency set (see below), at most 3 |
| `<poller-root>/state/` | `enabled.json`, `stages.json`, `decisions.jsonl`, `events.jsonl`, `supervisor.log`, `results/` |
| `~/.config/c11-pr-swift/credential.json` | `{"mode": "gh", "gh": "/opt/homebrew/bin/gh"}`, mode 600 |
| `~/Library/LaunchAgents/com.stage11.c11-pr-swift-poller.plist` | `render-plist --home ~` output; its PATH puts `/opt/homebrew/bin` first so `tart` and `git` resolve under launchd |

Steps: copy `bin/` (three files: the poller, `c11-pr-gate.py` and `atlas_build_slots.py`), clone the worktree, write `credential.json` and record `gh_configured` in `stages.json`, write `enabled.json` with the worktree path, install the plist, record `plist_installed`, then `launchctl bootstrap gui/$(id -u) <plist>`. Pre-warming `main`'s DerivedData is optional. A successful cold build posts success immediately; no warm confirmation build is queued.

## Maintenance

- **Health:** `launchctl print gui/$(id -u)/com.stage11.c11-pr-swift-poller` (state running, `runs` stays 1); `tail <poller-root>/state/decisions.jsonl` (one `result` per build, with `build_seconds`, `compile_seconds`, `test_seconds` and `post_seconds`); `<poller-root>/state/supervisor.log` for tracebacks.
- **Update after a merge:** first copy the new `c11-pr-swift-poller.py` to a temporary file in `<poller-root>/bin/` and verify its SHA-256 against `git show origin/main:scripts/c11-pr-swift-poller.py`. Then stop admission with `launchctl bootout gui/$(id -u)/com.stage11.c11-pr-swift-poller`. Run the staged new script as `/usr/bin/python3 <temporary-script> recover --root <poller-root>` and require `ready` before replacing the installed script; this matters on the first rollout because the old installed script may only kill the process group. Recovery terminates and waits for the old build's full live process tree, including descendants that moved into another process group, before clearing `running.json`. Copy any other replacement to a temporary file in `bin/`, verify its SHA-256 against `git show origin/main:<path>`, then rename the replacements over the installed files while the agent remains booted out. Bootstrap the LaunchAgent afterward. Verify `launchctl print` reports `state = running`, the old `running.json` is gone before bootstrap, and the decisions log records the next queue/status cycle; afterward, a held lock is valid only when paired with a current `running.json` and live build. Do not use `kickstart -k` as an update procedure because killing only the supervisor can orphan its build tree.
- **Disarmed** (`scope-stop`, `stuck`, `unauthorized` in the decisions): the process idles on purpose. Fix the cause (for example `gh auth status` as the build host's user), then kickstart.

- **Test quarantine:** `scripts/host-test-quarantine.tsv` has three columns: exact `c11Tests` or `c11LogicTests` selector, scope (`all` or `remote`; remote rows still carry the scope's 1.x name, which this poller and the main backstop parse as installed, until both are updated), and one-line reason. CI skips only `all` rows; the build host `remote-build.sh --mode test` skips both scopes and logs each scope. Naming a quarantined method exactly in `-only-testing:<target>/<Class>/testMethod` runs it instead of adding the automatic skip and logs that explicit request. `--no-host-quarantine` disables automatic skips.
- **Build caches:** DerivedData is keyed by dependency set: `cache/DerivedData-<key>`, where `<key>` is the first 12 hex of SHA-256 over both `Package.resolved` files (the xcodeproj one and the root one) and the `ghostty` and `vendor/bonsplit` gitlinks. One shared DerivedData broke live on 2026-10-10: `main` pins Sparkle 2.9.3 and older heads pin 2.8.1, and Xcode reused a precompiled Sparkle module across them. Before each build the poller marks its key most recent and removes all but the 3 most recently used caches (`cache-pruned` in the decisions). A passing build marks that key warm in `state/warmed-dependencies/`; the marker is removed when its cache is pruned. Cold and warm builds report their actual test or build result immediately, regardless of elapsed time.
- **`cache: stale module`:** if a build log still says `has been modified since the module file`, the poller posts `error` "cache: stale module" (never `failure`) and does not rebuild that head until a new push or a restart. If that error POST misses all three tries, the poller keeps it as a status-only retry: each cycle reposts the error, never reruns the build, and marks the head reported once a POST is accepted. Delete that key's `cache/DerivedData-<key>` and kickstart if it recurs.
- **Stale cache, other shapes:** a first build that fails in under a minute (from slot acquisition) with undefined-symbol linker errors, or a failed CodeSign or Ld command such as a leftover `.xctest`, is a stale cache, not the PR. The poller logs `stale-cache`, empties that key's `cache/DerivedData-<key>` except `SourcePackages`, removes its warm marker (`cache-wiped`), and runs a second invocation from the clean cache before posting anything terminal. That result is the status, so a real link error still posts `failure`. No other failure is built twice. If the wipe fails it posts `error` "cache: stale, wipe failed". The main backstop does the same once per attempt.
- **When `c11/pr-swift` cannot post,** the landing gate is the owner's full `c11LogicTests` run at the exact PR head through `remote-build.sh`, and the lead reads its `build.log` and `result.json` before merging.
- **`ghosttykit_missing`:** the head's Ghostty commit has no `~/.cache/cmux/ghosttykit/<gitlink>/` entry on the build host. The poller passes over that head without network calls and builds it once the entry exists; other heads are not held up. When `scripts/ghosttykit-checksums.txt` on `main` pins that gitlink, fetch it with `scripts/download-prebuilt-ghosttykit.sh` (`GHOSTTY_SHA=<gitlink>`, extracted into a staging directory and then moved to `~/.cache/cmux/ghosttykit/<gitlink>/`); otherwise building it is a human or ticket decision.
- **Stop now** (a wrong PR built, a fork touched, a crash loop): `launchctl bootout gui/$(id -u)/com.stage11.c11-pr-swift-poller`, then teardown if it should stay off.

## The service

`supervise` is one long-running process under launchd. It holds `supervisor.lock` for its lifetime and keeps the queue, rate-limit deadline, credential client, and reported heads in memory. Between cycles it sleeps until the next allowed poll (10 s, 2 s while a head waits for the slot, or the full `Retry-After` / reset deadline). On restart it rebuilds state from the GitHub API: before building a head it reads the commit's combined status, and a head whose `c11/pr-swift` status is already `success` or `failure` is recorded and skipped. Pending and `error` (cache fault) heads are built again. The only cross-invocation state is R2's `running.lock` and `running.json`, plus warm-cache markers. A disarmed supervisor (scope stop, `stuck`, 401) stays alive and idle so KeepAlive does not restart it into polling; a human clears the cause and restarts the service.

Each attempt gets a fresh attempt id. The gate runs through `atlas_build_slots.py`; its stdout and stderr go to `state/results/<attempt>-<n>.log` beside its folder `state/results/<attempt>-<n>` (plan, verdict, stage logs, result bundles). The log is retained for diagnostics and stale-cache detection; `verdict.json` is the verdict. GhosttyKit is linked from `~/.cache/cmux/ghosttykit/<ghostty gitlink>/` (the commit's `ghostty` gitlink, never the parent SHA).

Layout on the build host: `<poller-root>/bin/` holds `c11-pr-swift-poller.py` and `atlas_build_slots.py`, `<poller-root>/state/` the runtime state, and the build worktree lives elsewhere (`enabled.json` names it).

## Status delivery and budget (Orchestrator ruling)

A build cancelled because its PR merged, closed or left scope posts nothing (`revoked` with `during: watch` and the reason in the decisions), so that head keeps its `pending` "build started". A failed PR lookup (a non-404 response or an exception) is unknown, not a revoke: a running build continues and the next 5 s tick checks again (`revalidate-unknown`), and a queued head stays queued (`lookup-unavailable`). A new push mid-build stops the build and posts `error` "superseded" on the old head; a stop is never a `failure`.

There is no outbox. Each status POST gets three tries, waiting `Retry-After` when the response gives one and 1 s then 2 s otherwise. If all three fail the poller logs `status_undelivered` and moves on; the head is not marked reported, so the next cycle builds it again and posts a fresh result. The one exception is a stale-module cache fault: its `error` is retried status-only each cycle, without rebuilding (see Maintenance). `build_seconds` runs from slot acquisition (the child's `acquired_at` in `running.json`) to the end of the gate, including the second invocation after a stale cache; posting is logged apart as `post_seconds`. A slow pass is still a pass.

## Release validation reuse

For `release/*` only, the poller fetches the pinned repository's current `main` and captured release SHA without checking them out. It examines at most 100 commits on main's first-parent history. A candidate must have a current `CI main (macOS)` success for that exact commit; a `c11/pr-swift` success covers only the tests near a change and does not count. A present non-success in either accepted context blocks reuse, including pending, failure or error; `c11/main-atlas` is not accepted. The returned status SHA must match the queried commit. The lookup requests at most 100 status contexts and refuses partial evidence: `total_count` must equal the returned list length, with no next-page link. The two Git trees may differ only in:

- `CHANGELOG.md`;
- Markdown files under `docs/` (not `skills/`: the app ships those and tests read them);
- numeric `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` assignment values in `GhosttyTabs.xcodeproj/project.pbxproj`.

The comparison preserves every other byte and checks tree entry modes. Documentation entries must be ordinary non-executable blobs. Source, gitlinks, manifests such as `skills/MANIFEST.json`, non-Markdown files, executable or symlink documentation, project settings other than those version values, and unavailable or malformed evidence all force normal validation. Commit messages and ancestry alone never prove equivalence. Reuse runs before the build-slot check and takes no slot, even when a feature head ahead of it is waiting for capacity. A release that cannot reuse still follows normal slot admission. A fresh PR and remote-tip check precedes the status post. A successful reuse posts `reused <source context> <full SHA>` and records `reused_main_sha` and `reused_context`; its local build and phase seconds are zero because no build ran. It does not claim a fresh compile.

## Timings

A `result` record's `build_seconds` is the wall time from slot acquisition to the verdict. `compile_seconds` and `test_seconds` are the gate's own build and test stages, and `mode`, `logic_classes` and `flaky` say what it ran. `gate-start` carries `queued_seconds`. `verdict.json` in `state/results/<attempt>-<n>/` has every stage. `cache/test-times.json` keeps each class's last measured seconds, which is what the test budget counts; deleting it only makes the next run count every class as one second.

To time the whole path without touching the installed poller, run a scratch root with `supervise --root <scratch> --dry-run --only-prs 1,2`: it queues for a fleet lane, and `events.jsonl` gets a `dry-run-status` row for each status it would have posted.

## Recovery

`running.lock` is held by the build process and inherited across `exec`. A free lock is not proof the build is gone: a descendant started with `close_fds=True` drops the fd, and a child can move to another process group. On startup, before every start, and when stopping a running build, the poller snapshots the local process table and signals descendants as well as the recorded group. It sends TERM, then KILL after 10 seconds, and waits for all observed live descendants and the group to exit before clearing `running.json` or admitting another build. A process-table inspection failure does not count as a clean recovery. If a process remains after 60 seconds, or the lock is held and there is no pgid, it logs `stuck` and does not poll.

## Credentials

**gh mode is the active credential** (Atin's decision): the poller posts with the GitHub login the build host already has (`gh` as BenevolentFutures, `~/.config/gh/hosts.yml`). That token is already readable by every build on the build host, so an App adds no protection on this host; it would only narrow the poller's own identity. `~/.config/c11-pr-swift/credential.json` containing `{"mode": "gh"}` (optionally `"gh": "<path>"`; otherwise `gh` on PATH, then `/opt/homebrew/bin/gh`, since launchd's PATH has no Homebrew) selects it. Each request runs `gh auth token --hostname github.com` with `GH_TOKEN` and `GITHUB_TOKEN` removed from its environment, uses the token as the Bearer for that request only, and never logs or writes it. Scope: `GET /repos/Stage-11-Agentics/c11` must return id `1212901838`, that full name, and `permissions.push` true, or the poller disarms. If `gh` cannot produce a token, that outcome is kept apart from "missing", "revoked" and "no status": before a build the cycle starts nothing and logs `credential-unavailable` (the head stays queued and is retried after the cadence); while a build runs the check counts as unknown, so the build continues and the next 5 s tick checks again; in the build child it is a refusal before pending (exit 3), so nothing is posted. The same calls, admission, status context and rate-limit handling apply in both modes (a gh token gets 5000 requests an hour).

**GitHub App mode is the upgrade path** and needs only config: place `app.json` (`app_id`, `installation_id`) and `private-key.pem` in `~/.config/c11-pr-swift/`. When `app.json` exists it wins over `credential.json`. The App-mode scope check and key rotation are below.

## App key rotation (by hand)

No automated rotation. The previous key stays on disk until it has been shown to fail.

1. Generate a new key in the App settings.
2. Write it as `private-key.pem.new` (mode 600).
3. Verify it authenticates (`GET /app`).
4. `mv private-key.pem private-key.pem.old`, then `mv .new` into place.
5. Delete the old key in the App UI.
6. Verify the old key fails `GET /app`.
7. Delete `.old`.

`rotate_swap` performs steps 3 and 4 and refuses to move the live key until the new file authenticates. `rotate_drop_old` performs step 7 and refuses while the old file still authenticates.

## Teardown

`stages.json` lists what was done (`plist_installed`, `gh_configured`, and in App mode `app_installed`, `key_placed`). Teardown removes local state for every recorded stage, in order, and exits 2 at the first check that fails.

- `plist_installed`: `launchctl bootout`, then the plist is removed only when `launchctl print` no longer finds the service, the group recorded in `running.json` is ESRCH, and no process holds `supervisor.lock`.
- `app_installed`: `DELETE /app/installations/{id}` with the App JWT, then the authenticated absence check: `GET /app` must return this App's id (the key still works), and `GET /app/installations` must not list the installation. A rejected key is not absence.
- `key_placed`: the key is destroyed only after the checks above pass.
- `gh_configured`: removes the poller's `credential.json`. The gh login itself is not touched.

On the build host: `/usr/bin/python3 <poller-root>/bin/c11-pr-swift-poller.py teardown --root <poller-root>`, then remove `<poller-root>/bin`, `<poller-root>/worktree` and the then-empty `<poller-root>` by hand (teardown removes only `state/` and `cache/`). Stages recorded on the build host: `gh_configured`, `plist_installed`.

In gh mode, teardown is the bootout plus removing the poller's `state/` and `cache/` directories (there is no App to uninstall). Every completed teardown removes those two directories last, `stages.json` after everything else; if a removal fails (an absent path counts as removed), teardown prints the error, exits 2 and keeps `stages.json` so it can be run again.

An unknown stage is reconciled by hand and removes nothing.

## App-mode scope

Before any status post, an installation token minted without repository narrowing must see `GET /installation/repositories` return exactly repository id `1212901838`. Anything else stops the poller. Runtime status posts use a token narrowed to that repository only after the check passes. `GET /app/installations/{id}` is not the repository inventory. In App mode a missing key does not fall back to `gh`, `GITHUB_TOKEN`, `~/.netrc`, or `~/.config/gh`; gh mode is chosen only by `credential.json`.

## Budget measurements

`docs/release-speed.md`, PR gate.

## Retention

`state/decisions.jsonl` keeps the last 200 lines. A result directory for an attempt that is no longer queued is eligible for deletion after 7 days. No sweeper is installed.

## Fixtures

`scripts/c11-pr-swift-poller-test.py` runs the real `supervise`, `child` and `teardown` commands. Tools are swapped, not code paths: `C11_POLLER_FAKE_HTTP` points the real `AppClient` (real JWT signing with a disposable key) or `GhClient` (a fake `gh` on PATH) at a file-driven fake GitHub, and `C11_POLLER_GIT`, `C11_POLLER_ZIG`, `C11_POLLER_KIT_CACHE`, `C11_POLLER_LAUNCHCTL`, `C11_POLLER_PLIST`, `C11_ATLAS_SLOTS_DIR` and `C11_POLLER_CADENCE_S` name the stand-ins, and a stand-in `c11-pr-gate.py` sits beside the poller. `scripts/c11-pr-gate-test.py` drives the real gate with stand-in `xcodebuild` and `xcrun`. `supervise --cycles N` stops after N cycles. The LaunchAgent sets none of these.
