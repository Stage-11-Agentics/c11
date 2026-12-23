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

- Mailbox parity runs Python syntax only; native mailbox tests are in the main backstop's logic tests.
- The complete PR Swift poller harness runs in the hourly backstop; offline activity and its memory probe use the backstop's exact-head CLI rather than a separate PR compile.

## `c11/pr-swift`, the advisory build-host gate

`c11/pr-swift` is the advisory build-host compile plus full `c11LogicTests` gate, posted by the build host's existing user (same trust boundary as `remote-build.sh`; not a self-hosted runner and not a required check) with that user's `gh` login. Fork PRs are not built.

The PR jobs on Linux have no built CLI, so a Python script that tests it reaches PRs through a `c11LogicTests` case that runs it against the built app's CLI (`c11Tests/BundledSkillTests.swift`, for example `tests/test_cli_activity_analysis.py`). Such a script stays under the 60-second case limit. The other CLI scripts in `CI main (macOS)`'s python job run only after merge.

- **Build.** The armed build is Debug scheme `c11-logic` with the full `c11LogicTests` suite on eight parallel workers.
- **Verdict.** The status reports seconds and is red only for a build or test failure, including zero executed tests; elapsed time alone never posts failure. A successful first cold build posts success immediately, even over 120 s. An unreadable result bundle posts error. Compile and XCTest suite wall timings are observational xcresult fields; missing timings never change the verdict.
- **Slots.** The build host reserves slot 1 for the poller and slots 3-5 as three shared fleet lanes; slot 2 is the lane older copies use (`AGENTS.md`, Builds, Admission). The poller's installed slot script keeps its sustained-load guard on slots 1 and 2 until it is updated, and it changes only after merge, by the SHA-verified update procedure in `docs/c11-pr-swift-poller.md`.
- **Priority.** Normal, with xcodebuild capped at `-jobs 12` (Build-host priority, below).
- **Cache.** DerivedData is keyed by dependency set (`Package.resolved` plus submodule gitlinks; at most 3 kept), because one shared cache posted false failures when heads pinned different Sparkle versions.
- **Update.** The poller update procedure stages and SHA-verifies the new poller script before stopping admission, then runs that staged script's `recover` to terminate and wait for the recorded build process tree (including descendants in other process groups), atomically replaces the scripts, and bootstraps the LaunchAgent. Do not restart launchd alone while a build is active.
- **Operations.** Live on the build host since 2026-10-10 (LaunchAgent `com.stage11.c11-pr-swift-poller`, rooted in the poller's folder); maintenance owner Atin and the Orchestrator fleet; install, health, update, stop and teardown in `docs/c11-pr-swift-poller.md`.
- **Timings.** Historical one-class gate timings: cold pre-warm 115 s; warm builds 99 s (#632), 102 s (#586), 60 s (#585). The margin is thinnest when consecutive heads sit on different `main` bases.

What the poller does when it cannot post, and what gates a merge then, is the landing gate's (`AGENTS.md`, Builds).

## `CI main (macOS)`, the hourly backstop (`ci-hourly.yml`)

This is the run `AGENTS.md` calls the main backstop. The native backstop has one build job followed by four independent macOS test jobs: logic, host A, host B and Python/shell checks. The Linux poller-validation job and the markdown viewer's Playwright suite (`scripts/markdown-viewer/test.mjs`, its own macOS job) run alongside the build. Every job is required before recording green.

- It runs hourly and by `workflow_dispatch`; one run at a time, never cancelled, with one pending run that each newer request replaces.
- An admitted run tests main's tip at that moment (not its trigger), so pending pushes coalesce into the next admitted tip.
- A pass posts a `CI main (macOS)` commit status on the tested commit, and a run whose tip already has one skips.
- A failed tip lookup fails the run; a failed green-record lookup builds.

The compatibility smoke (macOS Compatibility) also runs hourly and by dispatch.

## `c11/main-atlas`, the build-host main-tip backstop

The separate build-host main-tip backstop (`scripts/c11-main-backstop.py`, install gated by the Orchestrator) posts `c11/main-atlas`, shares slot 1 with the PR poller and yields to PR work. It never writes the GitHub backstop context. Its independent install, health, update, stop and teardown are in `docs/c11-main-backstop.md`.

## Build-host priority

The build host runs other workloads beside c11's, so every c11 compile there either yields or is capped. No lock is shared between the two kinds and neither waits on the other.

| Build | Priority | xcodebuild jobs |
|---|---|---|
| `remote-build.sh`, every mode (seat builds, tests, mutation proofs, GhosttyKit, staging) | `nice -n 10`, applied on the host inside slot admission | uncapped |
| `c11/pr-swift` (`scripts/c11-pr-swift-poller.py`) | normal | `-jobs 12` |
| `c11/main-atlas` (`scripts/c11-main-backstop.py`): app, logic and host stages | normal | `-jobs 12` |
| Host-app lane (`scripts/c11-host-tests.py`), and the DeepSeek Harness lane, which builds through it | normal | `-jobs 12` |
| Perf lane (`scripts/c11-perf-lane.py`), never niced because that would skew its benchmarks | normal | `-jobs 12` |
| The release build (`scripts/release-local.sh`, through `remote-build.sh --release-cut`) | normal | `-jobs 12` |

`-jobs` limits concurrent build operations. It does not limit test workers, nor the code-generation threads inside one whole-module Swift compile (`-num-threads` stays at the core count), so the release build, the only whole-module one, can still pass 12 cores while it compiles its largest module. Nor does it limit the `zig build` a build phase runs when the Ghostty CLI helper is not cached. The poller, the backstop, the host-app lane and the perf lane run installed copies of their scripts, so a change to a cap reaches each only through its own update procedure. `remote-build.sh` ships its requester's copy, so a checkout older than this rule still builds at normal priority until it merges `main`. A build script started by hand on the build host gets neither rule: prefix it with `nice -n 10`.

## Release heads

A `release/*` head may reuse a successful main `c11/pr-swift` or `CI main (macOS)` result only when Git trees differ solely in numeric project version values, `CHANGELOG.md`, and Markdown under `docs/` or `skills/`. Any non-success in either accepted context blocks reuse, and the reused status cites the exact main commit and context.

## Quarantined tests

`scripts/host-test-quarantine.tsv` has exact `c11Tests` or `c11LogicTests` selector, scope (`all` or `remote`), and reason columns: CI skips only `all`, while `remote-build.sh` skips both scopes and logs each scope.

- An exactly named `-only-testing:<target>/<class>/<method>` selector is run with its automatic skip omitted.
- `--no-host-quarantine` disables automatic skips.
- A `--mode test` run with no `-only-testing` is `-only-testing:c11LogicTests`; a host-app selector is refused before anything ships.

## CI timing

`ci-timing.yml` records completed-attempt wall, queue, job and step seconds for CI, the hourly backstop and Drawbridge without mixing rerun attempts. Its `workflow_head_sha` identifies the workflow trigger, not necessarily the newer tip selected by the hourly target; the target log and green commit status identify that tested tip.

## Other lanes

None gates a merge, and each has its own page: the host-app lane (`docs/c11-host-tests-lane.md`), the DeepSeek Harness lane (`docs/c11-dsh-lane.md`) and the build-host perf lane (`docs/c11-perf-lane.md`).
