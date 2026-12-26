# Build-host c11 performance lane

The lane measures two command-search tests and the 64-agent fleet document from `c11LogicTests`, and one Markdown corpus bridge test from `c11Tests` on the current `main` tip once an hour, and skips a head already measured successfully. After three failed attempts at one head, it skips that head until a manual `--force` run. It runs on the build host under the existing user, uses the shared fleet build slot, writes one JSONL record per benchmark, and posts no GitHub status. A failed or unavailable measurement never blocks `main`.

The script runs from the staged, SHA-verified copy at `~/c11-perf-lane/bin/c11-perf-lane.py`; its source checkout is at `~/c11-perf-lane/worktree` with a separate DerivedData directory. It fetches the requested ref, refuses a dirty checkout, updates the pinned submodules, and invokes `xcodebuild` only through `<poller-root>/bin/atlas_build_slots.py`. It sets `C11_PERF_LANE=1`, and `TEST_RUNNER_C11_PERF_LANE=1` so the flag reaches the test runner, and runs these selectors serially:

- `CommandPaletteSearchEngineTests/testCommandSearchBenchmarkBeatsLegacyPipeline`
- `CommandPaletteSearchEngineTests/testSwitcherSearchBenchmarkBeatsLegacyPipeline`
- `MarkdownWebRendererTests/testCorpusBridgeSubmissionCostOnC11Checkout`
- `FleetObservabilityTests/testFleetDocumentBenchmarkAtSixtyFourAgents`

## Install after merge

Run these commands on the build host as the build host's user after this lane is merged:

```sh
mkdir -p "$HOME/c11-perf-lane/bin" "$HOME/c11-perf-lane/logs" "$HOME/c11-perf-lane/records" "$HOME/Library/LaunchAgents"
git clone --no-tags https://github.com/Stage-11-Agentics/c11.git "$HOME/c11-perf-lane/worktree"
git -C "$HOME/c11-perf-lane/worktree" fetch --no-tags origin refs/heads/main:refs/remotes/origin/main
git -C "$HOME/c11-perf-lane/worktree" show origin/main:scripts/c11-perf-lane.py > "$HOME/c11-perf-lane/bin/.c11-perf-lane.py.new"
EXPECTED_SHA="$(git -C "$HOME/c11-perf-lane/worktree" show origin/main:scripts/c11-perf-lane.py | shasum -a 256 | awk '{print $1}')"
STAGED_SHA="$(shasum -a 256 "$HOME/c11-perf-lane/bin/.c11-perf-lane.py.new" | awk '{print $1}')"
test "$EXPECTED_SHA" = "$STAGED_SHA"
chmod 700 "$HOME/c11-perf-lane/bin/.c11-perf-lane.py.new"
/bin/mv -f "$HOME/c11-perf-lane/bin/.c11-perf-lane.py.new" "$HOME/c11-perf-lane/bin/c11-perf-lane.py"
git -C "$HOME/c11-perf-lane/worktree" submodule update --init --recursive ghostty vendor/bonsplit
GHOSTTY_SHA="$(git -C "$HOME/c11-perf-lane/worktree" rev-parse HEAD:ghostty)"
if [ ! -d "$HOME/.cache/cmux/ghosttykit/$GHOSTTY_SHA/GhosttyKit.xcframework" ]; then
  mkdir -p "$HOME/.cache/cmux/ghosttykit/$GHOSTTY_SHA"
  (
    cd "$HOME/.cache/cmux/ghosttykit/$GHOSTTY_SHA"
    GHOSTTY_SHA="$GHOSTTY_SHA" \
      GHOSTTYKIT_OUTPUT_DIR="$HOME/.cache/cmux/ghosttykit/$GHOSTTY_SHA/GhosttyKit.xcframework" \
      "$HOME/c11-perf-lane/worktree/scripts/download-prebuilt-ghosttykit.sh"
  )
fi
sed "s|@HOME@|$HOME|g" \
  "$HOME/c11-perf-lane/worktree/scripts/launchd/com.stage11.c11-perf-lane.plist.in" \
  > "$HOME/Library/LaunchAgents/com.stage11.c11-perf-lane.plist"
plutil -lint "$HOME/Library/LaunchAgents/com.stage11.c11-perf-lane.plist"
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.stage11.c11-perf-lane.plist"
launchctl kickstart -k "gui/$(id -u)/com.stage11.c11-perf-lane"
```

The `StartInterval` is one hour; the kickstart runs the first sample immediately. Runs serialize with a lock under `state/`. A run that overlaps another exits successfully without starting a second build.

## Check and run

```sh
launchctl print "gui/$(id -u)/com.stage11.c11-perf-lane"
tail -n 3 "$HOME/c11-perf-lane/records/perf.jsonl"
tail -n 40 "$HOME/c11-perf-lane/logs/launchd.err"
git -C "$HOME/c11-perf-lane/worktree" show origin/main:scripts/c11-perf-lane.py | shasum -a 256
shasum -a 256 "$HOME/c11-perf-lane/bin/c11-perf-lane.py"
```

The two SHA-256 values must match. For an update, fetch `origin/main`, stage and verify its script the same way, boot out the LaunchAgent, wait for the current run to exit, atomically replace `bin/c11-perf-lane.py`, then bootstrap and kickstart it. Do not point the LaunchAgent at the worktree copy.

To run a sample immediately:

```sh
/usr/bin/python3 "$HOME/c11-perf-lane/bin/c11-perf-lane.py" \
  run --root "$HOME/c11-perf-lane" --ref main
```

Add `--force` to take a repeat sample for a head already measured or after three failed attempts. The LaunchAgent omits `ProcessType`, so it uses launchd's Standard process class, matching the poller.

```sh
/usr/bin/python3 "$HOME/c11-perf-lane/bin/c11-perf-lane.py" \
  run --root "$HOME/c11-perf-lane" --ref main --force
```

Each JSONL row includes the full tested SHA, the benchmark name, measured milliseconds, overall test state, run id, log path, elapsed build/test seconds after slot acquisition, `slot_wait_seconds`, acquired `slot`, and `load_average`. `slot_wait_seconds` includes the wait while another project holds the build host or fewer than 8 cores are free (`docs/c11-ci.md`, The build host's reservation); the run's log has that wait as one `reserve-wait` line. A slot admission timeout is recorded as `unavailable`; the lane's 1800-second timeout starts after admission and is recorded as `error`. **The series steps once where `xcodebuild_jobs` first appears (`12`):** from that row on xcodebuild is capped at `-jobs 12` (C11-767), so `elapsed_seconds`, which includes the compile, is not comparable with rows that lack the field; read a rise there as the cap, not a regression. The two search rows include reference and optimized timings; the corpus row includes payload bytes, median main-thread submission time and all samples. Passing result bundles are removed after their summary is read. Failed result bundles and logs are kept for 30 days; old logs and bundles are pruned on the next run. The append-only timing record is retained.

## Stop and remove

```sh
launchctl bootout "gui/$(id -u)/com.stage11.c11-perf-lane"
/bin/rm -f "$HOME/Library/LaunchAgents/com.stage11.c11-perf-lane.plist"
/bin/rm -rf "$HOME/c11-perf-lane"
```
