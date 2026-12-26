# c11 CI

What runs on a pull request, on `main` and on the build host, and what each one reports. `AGENTS.md` (Builds) keeps the short form and the landing gate; this page holds the detail behind them.

**Budget.** Stage 11's CI tiers (`code/platform/github-actions.md`): push ≤30 s, PR ≤2 min, backstop merge-triggered or hourly and only when something changed, every test with a hard timeout. PR CI stays cheap and compiles no Swift.

## Workflows and runners

- **Enabled:** CI (`ci.yml`), CI main (macOS) (`ci-hourly.yml`), c11 shareable, actionlint, macOS Compatibility, CI timing, Mailbox parity, Update Homebrew Cask, and GitHub's Dependabot.
- **Disabled:** Release, Nightly, Sign unpublished artifact, Drawbridge, Build GhosttyKit, CI lane watch and Sentry quota watch.

`gh workflow list --all` prints the current state.

- The hourly backstop (`CI main (macOS)`) runs on the free `macos-15` runner; the compatibility smoke runs on `macos-15` too.
- Only release, signing and nightly use the billed `macos-15-xlarge`, and all three are disabled: releases build and sign on the signing host (`skills/release/SKILL.md`).
- No self-hosted runner is used. Atin decides the boundary for any future access-restricted runner.

## PR CI (`ci.yml`)

`ci.yml` runs workflow guards, agent-runtime checks, remote-daemon tests and web typecheck in parallel. Main requires `workflow-guard-tests`, which judges all four and always reports: on a docs-only PR (Markdown, `docs/`, `notes/`, `Localizable.xcstrings`) the `scope` job skips them and the check passes in under a minute.

- `workflow-guards` and `agent-runtime-tests` each run as three jobs, cut by measured time. The required check waits for the slowest, so keep each group under 50 s and put a new script in the group with the most room (`docs/release-speed.md`, PR gate).
- Mailbox parity runs Python syntax only; native mailbox tests are in the main backstop's logic tests.
- The fast gate's own tests run here; the complete PR Swift poller harness runs in the hourly backstop; offline activity and its memory probe use the backstop's exact-head CLI rather than a separate PR compile.

## `c11/pr-swift`, the advisory build-host gate

`c11/pr-swift` is the fast build-host gate, within 2 minutes of the push for a typical PR: one incremental build of the app and both test bundles, then the logic tests near the change and the CLI scripts, side by side. It is posted by the build host's existing user (same trust boundary as `remote-build.sh`; not a self-hosted runner and not a required check) with that user's `gh` login. Fork PRs are not built.

- **What it runs, and what it leaves for main:** `docs/c11-pr-swift-poller.md`, The gate. Doubt about what a change can reach runs the whole logic suite.
- **Host-app tests are compiled, never run.** A `c11Tests` class that no longer compiles is red on the PR; one that fails is red after the merge.
- **CLI scripts.** The Linux jobs have no built CLI. The gate does, and runs the scripts listed in `scripts/c11-pr-gate.py` (`CLI_SCRIPTS`): those of `CI main (macOS)`'s python job, less one that is slow and deadline-bound. A new CLI script goes in both lists when it runs in under 15 seconds and does not depend on tight real-time deadlines, else in the hourly job alone.
- **Verdict.** The status reports seconds, what ran, and any class that passed only on its one retry. It is red for a build or test failure, including zero executed tests; elapsed time alone never posts failure.
- **Slots.** Slot 1 is the gate's alone. Slots 3-5 are the shared fleet lanes, for seat builds and the main backstop; slot 2 is the lane older copies use (`AGENTS.md`, Builds, Admission).
- **Priority.** Normal, with xcodebuild capped at `-jobs 12` (Build-host priority, below).
- **Cache.** The tree is kept built at main's tip between PRs. DerivedData is keyed by dependency set (`Package.resolved` plus submodule gitlinks; at most 3 kept), because one shared cache posted false failures when heads pinned different Sparkle versions. The Ghostty CLI helper is kept by commit in `~/.cache/c11/ghostty-helper`.
- **Update, health, stop, teardown:** `docs/c11-pr-swift-poller.md`. Do not restart launchd alone while a build is active. Live on the build host since 2026-10-10; maintenance owner Atin and the Orchestrator fleet.

What gates a merge when the poller cannot post is the landing gate's (`AGENTS.md`, Builds).

## `CI main (macOS)`, the hourly backstop (`ci-hourly.yml`)

This is the run `AGENTS.md` calls the main backstop. The native backstop has one build job followed by four independent macOS test jobs: logic, host A, host B and Python/shell checks. The Linux poller-validation job and the markdown viewer's Playwright suite (`scripts/markdown-viewer/test.mjs`, its own macOS job) run alongside the build. Every job is required before recording green.

- It runs hourly and by `workflow_dispatch`; one run at a time, never cancelled, with one pending run that each newer request replaces.
- An admitted run tests main's tip at that moment (not its trigger), so pending pushes coalesce into the next admitted tip.
- A pass posts a `CI main (macOS)` commit status on the tested commit, and a run whose tip already has one skips.
- A failed tip lookup fails the run; a failed green-record lookup builds.

The compatibility smoke (macOS Compatibility) also runs hourly and by dispatch.

## `c11/main-atlas`, the build-host main-tip backstop

The build-host main-tip backstop (`scripts/c11-main-backstop.py`) posts `c11/main-atlas` minutes after a merge. It is where the whole logic suite and the host-app classes run once a PR has landed, in a fleet lane of its own, and it never stops for a PR. A red main opens one `main-atlas-red` ticket on the board; later reds and the first green are comments on it. It never writes the GitHub backstop context. Its install, health, update, stop and teardown are in `docs/c11-main-backstop.md`.

## Build-host priority

The build host runs other workloads beside c11's, so every c11 compile there either yields or is capped. No lock is shared between the two kinds and neither waits on the other.

| Build | Priority | xcodebuild jobs |
|---|---|---|
| `remote-build.sh`, every mode (seat builds, tests, mutation proofs, GhosttyKit, staging) | `nice -n 10`, applied on the host inside slot admission | uncapped |
| `c11/pr-swift` (`scripts/c11-pr-gate.py`, run by the poller) | normal | `-jobs 12` |
| `c11/main-atlas` (`scripts/c11-main-backstop.py`): app, logic and host stages | normal | `-jobs 12` |
| Host-app lane (`scripts/c11-host-tests.py`), and the DeepSeek Harness lane, which builds through it | normal | `-jobs 12` |
| Perf lane (`scripts/c11-perf-lane.py`), never niced because that would skew its benchmarks | normal | `-jobs 12` |
| The release build (`scripts/release-local.sh`, through `remote-build.sh --release-cut`) | normal | `-jobs 12` |

`-jobs` limits concurrent build operations. It does not limit test workers, nor the code-generation threads inside one whole-module Swift compile (`-num-threads` stays at the core count), so the release build, the only whole-module one, can still pass 12 cores while it compiles its largest module. Nor does it limit the `zig build` a build phase runs when the Ghostty CLI helper is not cached (the PR gate and the main backstop keep it). The poller, the backstop, the host-app lane and the perf lane run installed copies of their scripts, so a change to a cap reaches each only through its own update procedure. `remote-build.sh` ships its requester's copy, so a checkout older than this rule still builds at normal priority until it merges `main`. A build script started by hand on the build host gets neither rule: prefix it with `nice -n 10`.

## The build host's reservation

The build host is shared with other projects. Its reservation tool (`C11_BUILD_HOST_RESERVE`, by default `~/.local/bin/atlas-reserve` on that host) lets one project hold the host while it cuts a release, and counts the free cores. Every heavy c11 job asks it for its turn before it starts (`gate --project c11 --need N`); `Reservation` in `scripts/atlas_build_slots.py` is the one implementation.

| Job | Cores (N) | Another project holds the host | Too few cores are free |
|---|---:|---|---|
| Seat build (`remote-build.sh`, and anything else admitted without a row of its own) | 8 | waits, up to the 90-minute admission limit | waits up to 10 minutes, then goes: it is niced |
| `c11/pr-swift` | 4 | waits; nothing is posted | waits up to 30 seconds, then goes: it outranks the niced builds |
| The poller's warm build of main | 4 | waits | waits |
| `c11/main-atlas` | 4 | defers after its 10-minute lane wait, and tries again | the same |
| Host-app and DeepSeek Harness lanes, build | 8 | defers after 20 minutes | the same |
| Host-app and DeepSeek Harness lanes, guest | 4 | defers after 15 minutes | the same |
| Perf lane | 6 | waits, up to the 90-minute admission limit | the same: a busy host skews what it measures |
| A guest from `sandbox-up.sh` | 4 | waits, and says so | refuses at once, with the numbers |
| A release cut (`release-local.sh`, `release-check.py`) | 12, 4 with `--reuse-build`, 8 for the check | stops with a numbered "Needs you" item | the same, with the tool's own question |

- **N is measured,** as the mean cores a job's processes use over their busiest minute: these builds are mostly incremental, so a short burst to 15 or 20 cores says little. A guest's is its virtual CPUs, a release build's its `-jobs` cap.
- **A waiting build holds no lane,** so c11's own release or another job can take it. After a hold ends, the host must stay free for two looks 15 seconds apart, because a release often ends one step and starts the next a second later.
- **Each step of a cut marks its hold** with its id, `(step 1a2b3c4d)` in the reason, so a run that stops early lets nothing go that is not its own. A c11 hold without a mark was taken by hand: it ends when its owner said, or when they let it go, whatever a cut does beside it.
- **A hold of c11's own lets c11's jobs through.** Work that is already running when a hold begins is never stopped.
- **The gate never holds a job by its own fault.** Where the tool is missing (a GitHub runner, a guest, the laptop), fails, or gives no answer in 15 seconds, the job goes ahead and logs `reservation gate skipped: <why>`.
- **Every wait is one JSON line** (`reserve-wait`: job, need, free cores, holder, reason, seconds waited, outcome), in the job's own log: a seat build's output, the poller's `state/decisions.jsonl`, the backstop's and the lanes' `state/events.jsonl`. An admitted build's row in `admission.jsonl` carries it too.
- `C11_RESERVE_NEED=<N>`, set on `sandbox-up.sh` or in a job's environment on the build host, changes one run's need; `0` leaves only the question of who holds the host.
- A checkout or an installed copy older than this rule does not ask, until it merges `main` or is updated.

A cut's own hold is `scripts/release_hold.py` (`skills/release/SKILL.md`, The build host). The tests are `tests/test_build_host_reservation.py` and each lane's own.

## Release heads

A `release/*` head may reuse a successful main `CI main (macOS)` result (never a `c11/pr-swift` one, which covers only the tests near a change) only when Git trees differ solely in numeric project version values, `CHANGELOG.md`, and Markdown under `docs/`. Any non-success in either context blocks reuse, and the reused status cites the exact main commit and context.

## Quarantined tests

`scripts/host-test-quarantine.tsv` has exact `c11Tests` or `c11LogicTests` selector, scope (`all` or `remote`), and reason columns: CI skips only `all`, while `remote-build.sh` skips both scopes and logs each scope.

- An exactly named `-only-testing:<target>/<class>/<method>` selector is run with its automatic skip omitted.
- `--no-host-quarantine` disables automatic skips.
- A `--mode test` run with no `-only-testing` is `-only-testing:c11LogicTests`; a host-app selector is refused before anything ships.

## CI timing

`ci-timing.yml` records completed-attempt wall, queue, job and step seconds for CI, the hourly backstop and Drawbridge without mixing rerun attempts. Its `workflow_head_sha` identifies the workflow trigger, not necessarily the newer tip selected by the hourly target; the target log and green commit status identify that tested tip.

## Other lanes

None gates a merge, and each has its own page: the host-app lane (`docs/c11-host-tests-lane.md`), the DeepSeek Harness lane (`docs/c11-dsh-lane.md`) and the build-host perf lane (`docs/c11-perf-lane.md`).
