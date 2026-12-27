# Release and PR speed

Budgets (Stage 11 doctrine): push ≤30 s, PR ≤2 min, release ≤20 min from cut to published and ≤15 min from tag to published. This page holds the measured baseline, the plan, and how to re-measure. Re-measure after any change to `release.yml`, the poller, or the build-host admission rules, and add a row.

PR CI, the hourly backstop and Drawbridge timings are recorded per attempt by `ci-timing.yml` (C11-538). Release timings come from `scripts/release-timing.sh [count]`, which prints one TSV row per `release.yml` run.

## Cut to published

One row per release, newest last. **Cut** is when the release branch is made and **published** when the GitHub release goes public, both local times. The step columns are minutes: **stage** is `release-local.sh --stage` (its build step in brackets), **check** is `scripts/release-check.py run` with the matrix it chose, the legs and the most guests at once (`timings.json`), **publish** is the tag to published. **Lost** is the rest: waits, reruns and hand steps, named. Over 20 minutes, the last column says which step to fix.

| Tag | Cut | Published | Cut to published | Stage (build) | Check: matrix, legs, guests | Publish | Lost |
|---|---|---|---:|---:|---|---:|---|
| v2.0.8 | 15:25 | 16:42 | 77 | 12 (10) | 53: full, 8, 1 | 3 | 9: Linux CLI built after the cut |
| v2.0.9 | 16:50 | 19:16 | 146 | 11 (9) | 8: full, 7, 2 | 18: 2 of work, 16 waiting for the build host | 108: about 95 the Mac running the cut asleep, the rest the report and the go |

## Release, tag to published (`release.yml`, free `macos-15`, one serial job)

| Tag | Job s | Build s | Deps s | Notarize s | Appcast s | Sentry s | Upload s |
|---|---:|---:|---:|---:|---:|---:|---:|
| v1.2.0 | 2475 | 2067 | 36 | 167 | 77 | 22 | 13 |
| v1.3.0 | 2366 | 2021 | 27 | 112 | 70 | 26 | 14 |
| v1.4.0 | 2404 | 2026 | 28 | 138 | 80 | 23 | 15 |
| v1.5.0 | 2126 | 1767 | 39 | 109 | 75 | 26 | 15 |
| v1.5.1 | 2838 | 2383 | 67 | 124 | 102 | 35 | 16 |
| v1.6.0 | 1932 | 1581 | 34 | 129 | 66 | 22 | 13 |
| v1.7.0 | 2113 | 1857 | 24 | 94 | 8 | 20 | 14 |

The build is 84-88% of the job. In v1.5.1's 2383 s build: universal (arm64 + x86_64) whole-module `-O` Swift compile about 1555 s, the uncached `zig build cli-helper` about 538 s, dependencies and the CLI about 235 s, link and dSYM about 55 s. DerivedData is not cached; Swift packages are. The same universal Release build on the build host (M2 Ultra) took 172 s fresh and 20 s warm. That baseline (to v1.7.0) was built with Xcode 16.4; releases are now pinned to Xcode 26.3 (see Release path below).

The appcast step used to clone Sparkle and xcodebuild its tools on every release (70-102 s). It now downloads the pinned, checksum-verified tarball through `scripts/fetch-sparkle-tools.sh` (8 s cold). The Sentry dSYM upload (continue-on-error) runs after the release upload, so it is off the tag-to-published path.

## Release prep (v1.6.0, 2026-10-31, PDT)

| Time | Stage |
|---|---|
| 13:27 | Release ticket created |
| 13:32 | PR #806 open (branch, bump, changelog) |
| 13:32-13:36 | GitHub CI and Drawbridge complete |
| 13:32-13:39 | The build host `release-local.sh --dry-run`, Release build 415 s, in parallel |
| 13:32-13:50 | `c11/pr-swift` waits: the poller logs `no-start reason=guest` every 25 s (Tiles sandbox guest) |
| 13:50-13:55 | `pr-swift` invocation 1, 293 s, green but cold, so the poller posts pending and retries |
| 13:55-13:59 | `pr-swift` invocation 2, 246 s; reported as 536 s |
| 13:58 | Tag pushed |

Critical path: 18 min of guest yield plus 9 min of gate, of which 4.5 min was the cold-cache retry.

## PR gate

The budget is 2 minutes from push to every required check green.

### Before C11-777 (heads pushed 2026-12-21 to 2026-12-25)

`c11/pr-swift`, on the build host. Queue times come from GitHub's push and status times (36 heads that built), build and test times from the poller's `result` rows (26 green builds), and the phases inside the build from the 12 result bundles still on disk.

| Stage | Median s | p90 s | Worst s | Where it goes |
|---|---:|---:|---:|---|
| Push to build start | 32 | 461 | 1262 | 25 s polling, then sandbox guests (feature heads wait up to 10 min for them) and the slot shared with the main backstop |
| Slot to verdict | 219 | 504 | 739 | the three rows below |
| Compile | 129 | 277 | 558 | next table |
| Tests, whole suite, 8 workers | 71 | 141 | 222 | 7,317 cases, 650 s of test time; `C11MigrationTests` is one class of 40 to 128 s and one class never splits across workers |
| xcodebuild around them | 24 | | 63 | package resolution, launch, writing the bundle |
| **Push to `c11/pr-swift` green** (31 heads) | **401** | 1386 | 2015 | 0 of 31 heads were inside 120 s; the fastest took 173 |

| Inside the compile | Median s | Worst s | Why |
|---|---:|---:|---|
| `Run Script` phase | 68 | 87 | builds the Ghostty CLI helper with zig from nothing every time: the poller's `git clean -ffdx` in `ghostty` deletes zig's cache, and nothing else compiles while it runs |
| `ContentView.swift` batch | 33 | 61 | one batch of type checking that the rest of the app waits for |
| SDK stat cache | 2 | 92 | rebuilt on every invocation, slow when the disk is cold |

GitHub's jobs, 25 heads, run time (queue is 6 to 7 s each):

| Job | Median s | Worst s | Done after push, median s |
|---|---:|---:|---:|
| `workflow-guard-tests` (required; waits for the four below) | 5 | 8 | 170 |
| `agent-runtime-tests` | 136 | 146 | 158 |
| `workflow-guards` | 83 | 97 | 106 |
| `remote-daemon-tests` | 36 | 49 | 61 |
| `web-typecheck` | 16 | 27 | 41 |
| `c11 shareable` | 36 | 43 | 46 |
| `actionlint` | 12 | 15 | 20 |
| `scope` | 6 | 11 | 13 |
| `Mailbox parity` | 9 | 11 | 16 |

`agent-runtime-tests` runs 18 scripts one after another: 86 s of wrapper tests, then 43 s of plugin tests.

### After (2026-12-25, throwaway PRs opened one at a time and closed)

Real changes from recent PRs, replayed as reverts, each pushed as its own PR. A dry-run poller on the build host judged them, with the gate's branch standing in for `main` as it will after the merge. Other seats were building at the same time (one-minute load 22 to 55 at admission).

| Change | Push to build start s | Compile s | Tests s | **Push to verdict s** | Old gate s | Push to required check green s |
|---|---:|---:|---:|---:|---:|---:|
| One test file (#1030) | 15 | 14 | 14 | **44** | 408 | 95 |
| 1 app file | 10 | 21 | 14 | **49** | | 92 |
| 4 app files (#1025) | 15 | 37 | 15 | **72** | 256 | 95 |
| Scripts only (#1021) | 11 | 72 | 17 | **103** | 214 | 98 |
| 10 app files, 26 in all (#1026) | 9 | 65 | 26 | **107** | 343 | 129 |

The old gate's times run from the PR's first check to `c11/pr-swift` green. The required check's median over 41 green runs is 95 s; three took 121 to 129 s, and the one traced had waited about 20 s for GitHub's runners. It was 170 s.

"Typical" is a PR of up to about 25 files that changes no project setting, package, submodule or shared test helper, with no other PR ahead of it. A change that needs the whole logic suite took 99 s from slot to verdict (15 s build, 84 s tests, 7,278 tests).

A broken PR is red about as fast. The last three rows come from the round before, where each PR also carried the gate's own changes, which adds time.

| Deliberate break | Push to red s |
|---|---:|
| Compile error in the app | 23 |
| Wrong result in app code, failing assertions nearby | 81 |
| Wrong result in app code that **crashes** the test process | **131**, over budget: each crash restarts the process |
| Compile error in a `c11Tests` class | 54 |
| One failing assertion in a test | 87 |
| Broken CLI script | 89 |

What bought the time:

| Change | Effect |
|---|---|
| The Ghostty CLI helper is kept by commit (`~/.cache/c11/ghostty-helper`) | 68 s off every build |
| No waiting for guests or the main backstop, and a poll every 10 s | 23 s at the median, up to 20 min |
| No second full build after a red one, or after a flake | the whole gate again |
| Tests near the change, on 12 workers | the test stage falls from a median of 71 s to 14-26 s |
| `WorkspaceRowView.body` split in three | its type check falls from 12.2 s to under 0.8 s |
| `C11MigrationTests` split in four | one class no longer holds a test run for 40 to 128 s |
| `workflow-guards` and `agent-runtime-tests` as three jobs each | the required check falls from 170 s to 95 s |

**What limits it now.** PRs pushed together queue in one lane, 30 to 100 s each. The slowest GitHub groups are the OpenCode wrapper test (43 s of real probe timeouts) and the plugin tests (45 s).

**To re-measure:** the poller's `result` rows (`state/decisions.jsonl`) carry the stage seconds, `gate-start` the queue time, and `ci-timing.yml` the GitHub jobs.

## Plan, ranked by minutes saved per unit of effort

| # | Change | Saves | Needs |
|---|---|---|---|
| R1 | Sparkle tools from the pinned tarball | ~1.5 min per release | done |
| R2 | Sentry upload after publish | ~0.5 min to published | done |
| R3 | Exact-key zig helper cache | ~9 min per release | C11-538 C |
| R4 | Cache the zig toolchain | ~45 s (52 s to 8 s) | #811 |
| P1 | Release heads skip the guest yield, or reuse a main pass when the release tree is that commit plus version and changelog | ~18 min of prep (v1.6.0) | Lead (poller) |
| P2 | A green cold `pr-swift` run posts success instead of pending plus a rerun | ~4.5 min when cold | Lead (poller) |
| Q2 | Shard `CLIResolutionSnapshotTests` | `pr-swift` ~300 s to ~150 s | C11-538 B |
| B | Release on the build host through `release-local.sh`: the build runs before the go, then sign, notarize and publish on the build host | ~30 min | done (C11-542, C11-541) |

## Release path (C11-542, C11-541)

Atin decided on 2026-10-31: build-host builds and signs his releases, so a release runs while his Mac sleeps; c11 ships for Apple silicon only (Intel Macs stay on 1.7.0); the Xcode 26 look is fine. `scripts/release-local.sh` is the release path. `release.yml` is a manual fallback on `macos-26`, and a tag push starts no workflow.

Releases run on the build host in `<release-root>`, a clean checkout of the tested head, with the build in place and the signing keychain:

```bash
C11_SIGNING_KEYCHAIN=$HOME/Library/Keychains/acetate-release.keychain-db \
  scripts/release-local.sh --host local [--dry-run | --reuse-build] vX.Y.Z
```

- `--host local` builds in place: `remote-build.sh --host local` runs the same admitted build (`atlas_build_slots.py`) from `$HOME` with no ssh hop.
- Signing-keychain mode takes one launchd unlock lease of the build host's release keychain (`acetate-release`, shared with Acetate; locked at rest; `~/.acetate-release/bin/release_keychain.sh`), passes the keychain to codesign and notarytool, reads the Sparkle key from it into the run's 0700 temp directory, and relocks on every exit path. `C11_SIGNING_IDENTITY` is the single identity setting.
- The keychain holds the Developer ID (Authentic Technologies Inc., team UKQ4QALWD4) and the `acetate-notary` profile, both from Acetate's operator-run provisioning, plus the `c11mux` Sparkle key, which Atin moved with `scripts/move-sparkle-key-to-atlas.sh` on 2026-10-31. Notarization uses `c11-notary`, else `acetate-notary`, and the log names the profile and team.
- Before the go, `--dry-run` builds the tested head (cold, wholemodule, arm64, Xcode 26.3) while staging is smoked and CI runs. After the go, `--reuse-build` checks that build's identity, then signs, notarizes, publishes and dispatches the Homebrew update.
- `scripts/atlas-signing-check.sh [--full]` (agent-safe) proves the path from a non-GUI ssh session and fails unless the keychain ends locked.

| Measured on the build host, 2026-10-31 | Seconds |
|---|---:|
| Release build, arm64, clean (`remote-build.sh`, plus 54 s slot wait) | 370 |
| Full dry run, signing-keychain mode, `--host local`, cold arm64 build | 402 (build 375) |
| Dry run reusing the build, everything but notarization and upload | 25 |
| Real notarization of app and DMG, with stapling and the signed DMG | 80 |

Releases through `release-local.sh` on the build host, from `build-release-local/timings.jsonl`:

| Tag | Dry run s (build s) | Real run s, `--reuse-build` | Start to published s | Notarize app + DMG s | Publish s | Homebrew s |
|---|---:|---:|---:|---:|---:|---:|
| v1.7.5 | 469 (439) | 112 | 105 | 69 (32 + 37) | 9 | 2 |
| v1.7.6 | 460 (425) | 114 | 106 | 69 (32 + 37) | 9 | 2 |
| v1.7.7 | 563 (513) | 105 | 96 | 61 (32 + 29) | 9 | 2 |
| v1.7.8 | 475 (440) | 137 | 130 | 85 (47 + 38) | 9 | 2 |
| v1.7.9 | 465 (439) | 116 | 108 | 70 (32 + 38) | 10 | 2 |
| v1.8.0 | 411 (385) | 111 | 104 | 70 (32 + 38) | 11 | 2 |
| v1.8.1 | 493 (464) | 120 | 112 | 78 (40 + 38) | 10 | 2 |
| v2.0.0 | 641 (612) | 125 | 116 | 73 (35 + 38) | 12 | 2 |
| v2.0.1 | 655 (620) | 109 | 100 | 63 (33 + 30) | 13 | 2 |
| v2.0.2 | 632 (534), `--stage` | 119 | 110 | 70 (33 + 37) | 12 | 2 |
| v2.0.3 | 893 (770), `--stage` | 147 | 136 | 84 (37 + 47) | 14 | 1 |
| v2.0.4 | 874 (753), `--stage` | 137 | 127 | 89 (43 + 46) | 12 | 2 |
| v2.0.5 | 640 (535), `--stage` | 139 | 130 | 78 (39 + 39) | 12 | 2 |
| v2.0.6 | 676 (578), `--stage` | 126 | 117 | 80 (41 + 39) | 11 | 2 |
| v2.0.7 | 741 (636), `--stage` | 128 | 119 | 78 (41 + 37) | 14 | 2 |
| v2.0.8 | 703 (594), `--stage` | 139 | 130 | 80 (42 + 38) | 26 | 1 |
| v2.0.9 | 685 (568), `--stage` | 128 | 119 | 79 (41 + 38) | 13 | 2 |

v2.0.2's run before the tag was `release-local.sh --stage` (#424): the real run's signing, app and DMG notarization (33 + 39 s) and appcast signing, nothing published, so its first column includes notarization; guests then took the staged update through Sparkle before the tag. The real run after the tag signed and notarized the same build again.

v2.0.3's run before the tag was a `--stage` run too (app and DMG notarization 41 + 39 s). Its build step took 770 s against v2.0.2's 534; the build host's load average was near 100 from other work during that build.

v2.0.4's run before the tag was a `--stage` run as well (app and DMG notarization 52 + 38 s); its build step took 753 s. It is the first release whose DMG `release-local.sh` signs itself from the signing keychain (#962), in both runs, with no keychain prompt.

v2.0.5's run before the tag was a `--stage` run (app and DMG notarization 41 + 38 s); its build step took 535 s. The real run came four days later and reused that build.

v2.0.6's run before the tag was a `--stage` run (app and DMG notarization 34 + 38 s); its build step took 578 s. The real run followed an hour later.

v2.0.7's run before the tag was a `--stage` run (app and DMG notarization 42 + 38 s); its build step took 636 s. The real run followed an hour and a quarter later.

v2.0.8's run before the tag was a `--stage` run (app and DMG notarization 43 + 38 s); its build step took 594 s, the first cut built at normal priority with `-jobs 12` (#1023). The real run started 67 minutes after it; publishing took 26 s, where v2.0.7's took 14.

v2.0.9's run before the tag was a `--stage` run (app and DMG notarization 42 + 47 s); its build step took 568 s. It is the first cut through `scripts/release_hold.py` and the first real `scripts/release-check.py` run. From the cut to every guest check passed took 20 minutes, 8.3 of them guests, where v2.0.8's guests took 53. The work, without the waits, comes to about 22 minutes. Two things to fix: the Mac driving the cut slept for about 95 minutes, and another project held the build host when the tag went out, so the tag was public for 18 minutes before its release. Asking for the host before pushing the tag would have kept the two together.

End-to-end rehearsal (#815 proof, 2026-10-31, nothing published): scratch release branch to would-publish in 8 min 52 s. Cheap CI was green at 1:57, `c11/pr-swift` at 3:45 (166 s), the build-host dry run finished at 7:10, and notarization at 8:52. With the build done during the staging smoke, tag to published is about 2.5 min. Each run appends its step seconds to `build-release-local/timings.jsonl`; add a row to the release table above.

Xcode 16.4 runs only through macOS 26.1.x ([Apple's support table](https://developer.apple.com/support/xcode/)), which is why the pin moved to Xcode 26.3 (DTXcode 2630).
