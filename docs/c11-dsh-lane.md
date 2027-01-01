# DeepSeek Harness lane (each new dsh release, in a guest)

c11's DeepSeek Harness (`dsh`) support rests on that project's plugin, flag and storage formats, and dsh publishes a release every few days. This lane tries each new release with main's c11 in a disposable sandbox guest, so a break shows up as a ticket and not on an operator's screen. It is never a merge gate: it posts no GitHub status, and a red run reaches the Lattice board.

dsh never runs on the build host, not even `--version`. There it is only downloaded and unpacked.

## What a run does

`scripts/c11-dsh-lane.py run` runs on the build host as its existing user, from a staged SHA-verified copy at `~/c11-dsh-lane/bin/`, under the LaunchAgent `com.stage11.c11-dsh-lane`, once an hour. Most wakes find nothing to do and end in seconds.

1. **Pick.** Fetch `main` into the lane's own clone, and ask the npm registry for the release published last. Prereleases count, since dsh's newest is usually one; a deprecated version does not. A run follows when that release has no result yet; when main has moved past docs and the last result is a day old (six hours if it was red); or with `--force`. Three runs that could not be done at one release and tip stop it until either changes.
2. **Stage.** `scripts/fixtures/dsh-stage.sh`, the script `sandbox-agent.sh stage dsh` uses, unpacks dsh and a checksummed Node under `~/c11-dsh-lane/stage`. npm runs with package scripts off. Two staged releases are kept, older ones are deleted. A release that refuses that Node is red at once: the pin in that script has to move.
3. **Build.** Main's Debug app, through the shared fleet build slots.
4. **Wait for a guest.** The host-app lane's gate: no Tart guest running, nothing under `~/.c11-sandbox/runs` changed for 10 minutes, one-minute load under 40, 50 GiB free (`START_GIB` in `scripts/guest_floors.py`), and not from 2 to 6 AM host local time (`WINDOW_HOURS`, same file). Then the build host's reservation, for the guest's 4 cores (`docs/c11-ci.md`). After 15 minutes the run defers to the next wake. Free space is read where the guests' disks live, again under the clone lock, right before the clone.
5. **Check.** Clone the golden as `c11-ht-dsh-<run>`, copy the app, dsh and the `dsh-*` fixtures in, start c11, and run `scripts/fixtures/dsh-guest-checks.py` on the scripted model: no key, and the dsh process can connect only to its own guest. Before the copy and again before the checks, 40 GiB must still be free (`GO_ON_GIB`, same file), or the run defers to the next wake. The guest phase ends after 45 minutes at most, and the guest is deleted on every exit path.
6. **Record, then report.** One row per run in `records/runs.jsonl`: release, tip, state, seconds, failed checks. The log, the results and dsh's staging log stay under `results/<run>/` for 14 days.

**Why its own build.** The lane needs an app at a commit it can name. The main backstop rebuilds and wipes its cache on its own schedule, and the host-app lane's products don't say which commit they hold after a deferred or stopped run, so taking either would be a race. A separate DerivedData costs disk (one is kept) and a few minutes when dependencies move, and seconds otherwise. The guest gives the app the tagged bundle id c11 asks of a Debug build.

## Sharing the guest

The lane imports `scripts/c11-host-tests.py` from the checkout it tests and uses that lane's gate, claims, clone lock, yield, teardown, build and board delivery (`docs/c11-host-tests-lane.md`, Ownership and Owners come first).

- **One lane at a time.** Both hold guests under one lock, `~/.c11-sandbox/host-tests.run.lock`. This lane takes it only once its app is built, and lets go between looks while it waits; the host-app lane skips a wake while it is held.
- **Owners come first.** The guest's name and claim are the ones `sandbox-up.sh` preempts, within 30 s. The run is recorded as `yielded` and tried again.
- **Nobody's live guest is swept.** Either lane deletes a recorded guest only when the process that made it is gone.

## The board

| Run | Board |
|---|---|
| failure | create a bug tagged `dsh-lane-red` ("dsh <version> fails c11's checks") with each failed check, what it proves and why it failed; comment on it if one is open |
| first success after red | one comment on the open ticket; whoever owns it closes it |
| could not run | every third in a row, on a `dsh-lane-infra` ticket with the log tail |
| success, yielded, deferred, nothing to do | nothing |

A check that fails gets a second try. One that passes then counts as passed, and the row keeps its `first_try` reason. After four failed checks the rest are left out.

## Adding a check

Write a function in `scripts/fixtures/dsh-guest-checks.py` under `@check("what it proves", seconds)`. It makes its own panels with `dsh_panel()`, `launch()` or `shell()`, waits with `wait()`, and calls `expect()` for each fact. Panels are closed for it. It must not depend on another check. `scripts/c11-dsh-lane-test.py` fails when the limits add up to more than the guest's time.

To run one by hand in an owner's guest, on any release:

```sh
scripts/sandbox-up.sh <run> <app>
C11_SANDBOX_DSH_VERSION=<version> scripts/sandbox-agent.sh <run> stage dsh
scripts/sandbox-exec.sh <run> /bin/zsh -c 'export GUEST_APP=<guest_app> GUEST_SOCKET=<socket>; exec /usr/bin/python3 -u ~/c11-sandbox/agents/dsh/dsh-guest-checks.py resume'
```

`sandbox-up.sh` prints `guest_app` and `socket`. No name runs them all; `--list` prints them.

## Install (after merge, on the operator's go)

On the build host, as its user. First mint a board token for this lane (actor `agent:c11-dsh-lane`, project `c11`) straight into `~/.config/stage11/c11-dsh-lane.env`, mode 0600, as `LATTICE_REMOTE_STAGE11_TOKEN=<token>`, never printing it.

```sh
L="$HOME/c11-dsh-lane"; W="$L/worktree"
mkdir -p "$L/bin" "$L/logs" "$L/board" "$HOME/Library/LaunchAgents"
git clone --no-tags https://github.com/Stage-11-Agentics/c11.git "$W"
git -C "$W" show origin/main:scripts/c11-dsh-lane.py > "$L/bin/.c11-dsh-lane.py.new"
test "$(git -C "$W" show origin/main:scripts/c11-dsh-lane.py | shasum -a 256 | awk '{print $1}')" = \
     "$(shasum -a 256 "$L/bin/.c11-dsh-lane.py.new" | awk '{print $1}')" \
  && chmod 700 "$L/bin/.c11-dsh-lane.py.new" \
  && /bin/mv -f "$L/bin/.c11-dsh-lane.py.new" "$L/bin/c11-dsh-lane.py"
cat > "$L/bin/lattice-lane" <<'WRAPPER'
#!/bin/sh
# The lane's own board token, for this process only; never the shared remotes.json.
set -a
. "$HOME/.config/stage11/c11-dsh-lane.env"
set +a
exec "$HOME/.local/bin/lattice" "$@"
WRAPPER
chmod 700 "$L/bin/lattice-lane"
(cd "$L/board" && git init -q . && "$L/bin/lattice-lane" remote attach stage11 c11)
```

One run by hand first. It takes a guest and writes nothing to the board:

```sh
DEVELOPER_DIR=/Applications/Xcode-26.3.app/Contents/Developer \
  /usr/bin/python3 "$L/bin/c11-dsh-lane.py" run --root "$L" --force --dry-run
```

Then the schedule:

```sh
sed "s|@HOME@|$HOME|g" "$W/scripts/launchd/com.stage11.c11-dsh-lane.plist.in" \
  > "$HOME/Library/LaunchAgents/com.stage11.c11-dsh-lane.plist"
plutil -lint "$HOME/Library/LaunchAgents/com.stage11.c11-dsh-lane.plist"
launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/com.stage11.c11-dsh-lane.plist"
launchctl kickstart "gui/$(id -u)/com.stage11.c11-dsh-lane"
```

The checks, the staging script, the disk floors (`scripts/guest_floors.py`) and the host-app lane's code come from the clone at each run's tip, so they need no update. The lane script itself does: stage and verify it the same way, `launchctl bootout`, `stop`, replace `bin/c11-dsh-lane.py`, bootstrap. Never point the LaunchAgent at the clone's copy.

## Health, stop, remove

```sh
L="$HOME/c11-dsh-lane"
/usr/bin/python3 "$L/bin/c11-dsh-lane.py" health --root "$L"
tail -n 3 "$L/records/runs.jsonl"
tail -n 40 "$L/logs/launchd.err"
```

`health` prints the service state, the installed and `main` script SHA-256 (they must match), the active run, this lane's guests, the staged releases, and the last event and run.

To stop, end the schedule, then the run. `stop` signals only this root's recorded run, whose handler deletes its guest, and then deletes a guest recorded under this root whose run is gone.

```sh
launchctl bootout "gui/$(id -u)/com.stage11.c11-dsh-lane"
/usr/bin/python3 "$L/bin/c11-dsh-lane.py" stop --root "$L"
```

To remove it, stop it, then run each of these on its own:

```sh
/bin/rm -f "$HOME/Library/LaunchAgents/com.stage11.c11-dsh-lane.plist"
/bin/rm -rf "$HOME/c11-dsh-lane"
/bin/rm -f "$HOME/.config/stage11/c11-dsh-lane.env"
```

Revoke its board token too. Nothing else on the host belongs to this lane; npm's cache lives in the stage while it is built and goes with it.

## Tests

`python3 scripts/c11-dsh-lane-test.py` runs the whole lane on stand-ins in about 12 s: a green and a red run, deferral on a running guest, on the other lane and on low disk (at the start and at the clone), a yield, a stop, a guest that never answers. The stand-in dsh leaves a mark if the host ever runs it, and every test looks for that mark. No CI job runs this file or the host-app lane's; run both after changing either script.
