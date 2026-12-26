#!/usr/bin/env python3
"""The dsh lane: does the newest DeepSeek Harness release still work in c11?

On the build host, under a LaunchAgent: find the newest published dsh, stage it (download and unpack
only), build main's app, and run scripts/fixtures/dsh-guest-checks.py against both in a disposable
c11-ht-* guest on a scripted model. Red opens or comments on a `dsh-lane-red` board ticket. It posts
no GitHub status and gates nothing. docs/c11-dsh-lane.md.

dsh never runs on this machine, not even `--version`.

The guest gate, claims, clone lock, yield, teardown, build and board delivery are the host-app lane's
own (scripts/c11-host-tests.py), imported from the checkout under test. Both lanes hold guests under
that lane's one host-wide lock, so they never have a guest at the same time.

    c11-dsh-lane.py run --root <dir> [--ref main] [--force] [--dry-run]
    c11-dsh-lane.py health|stop --root <dir>
"""
from __future__ import annotations

import fcntl
import hashlib
import importlib.util
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time
import urllib.request
import uuid
from datetime import datetime
from pathlib import Path

REGISTRY = os.environ.get("C11_DSH_LANE_REGISTRY", "https://registry.npmjs.org/@deepseek-ai%2fdsh")
LABEL = "com.stage11.c11-dsh-lane"
RED_TAG = "dsh-lane-red"
INFRA_TAG = "dsh-lane-infra"
ACTOR = "agent:c11-dsh-lane"
KEEP_STAGES = 2                # dsh installs kept on disk, the one under test included
STAGE_TIMEOUT_S = 900
GUEST_TIMEOUT_S = 2700         # clone through teardown
GUEST_WAIT_S = 900             # how long a built run waits for a free guest before deferring
GUEST_POLL_S = 30
RUN_TIMEOUT_S = 8100           # stage, slot admission, build, guest wait and guest, and 10 minutes over
RETEST_GREEN_S = 24 * 60 * 60  # a new main tip on an already green dsh waits this long
RETEST_RED_S = 6 * 60 * 60     # and this long on a red one
APP = "c11 DEV.app"
BUNDLE_ID = "com.stage11.c11.debug.dsh-lane"
VERSION = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?")


class DshRefusesNode(RuntimeError):
    """dsh-stage.sh's exit 3: this release does not accept the Node a guest gets."""


# ---------------------------------------------------------------- the host lane, borrowed

def load_host_lane(worktree: Path):
    """A private copy of the host-app lane's module, set up for this lane. Its file is never edited."""
    path = worktree / "scripts" / "c11-host-tests.py"
    spec = importlib.util.spec_from_file_location("c11_host_lane_for_dsh", path)
    ht = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ht)
    ht.BOARD_ACTOR, ht.RED_TAG, ht.INFRA_TAG = ACTOR, RED_TAG, INFRA_TAG
    ht.GUEST_TIMEOUT_S, ht.RUN_TIMEOUT_S = GUEST_TIMEOUT_S, RUN_TIMEOUT_S
    ht.KEEP_CACHES = 1
    action, text = ht.report_action, ht.report_text

    def report_action(state, tip, records, red_open, infra_open):
        done = action(state, tip, records, red_open, infra_open)
        if done and done["op"] == "create":
            dsh = records[-1].get("dsh") or "the newest release"
            done["title"] = (f"dsh {dsh} fails c11's checks (main {tip[:10]})" if state == "failure"
                             else f"dsh lane cannot run (dsh {dsh}, main {tip[:10]})")
        return done

    def report_text(row, newer=None):
        return f"DeepSeek Harness {row.get('dsh') or '(unknown)'}, published {row.get('dsh_published') or '?'}.\n" + text(row, newer)

    ht.report_action, ht.report_text = report_action, report_text
    return ht


def guest_class(ht):
    class LaneGuest(ht.Guest):
        def _tart(self, deadline, *args):
            # Guest.boot holds the clone lock here, so nothing else can start a clone after this look.
            if args[0] == "clone":
                free = ht.free_gib(ht.vm_folder())
                if free < ht.guest_floors().START_GIB:
                    raise BlockingIOError(f"only {free:.0f} GiB free")
            super()._tart(deadline, *args)
    return LaneGuest


# ---------------------------------------------------------------- decisions

def newest_release(document: dict) -> tuple[str, str]:
    """(version, publish time here) of the release published last, prereleases included: dsh's own newest
    is usually one. A deprecated version is a withdrawn one."""
    times = document.get("time") or {}
    live = [v for v, about in (document.get("versions") or {}).items()
            if VERSION.fullmatch(v) and times.get(v) and not (about or {}).get("deprecated")]
    if not live:
        raise ValueError("the registry lists no dsh release")
    newest = max(live, key=lambda v: times[v])
    at = datetime.fromisoformat(times[newest][:19] + "+00:00").astimezone()
    return newest, at.isoformat(timespec="minutes")


def fetch_release() -> tuple[str, str]:
    with urllib.request.urlopen(REGISTRY, timeout=60) as reply:
        return newest_release(json.load(reply))


def decide(ht, records: list[dict], dsh: str, tip: str, changed: list[str] | None, force: bool,
           now: float) -> str:
    """run, or why not: unchanged | docs-only | not-yet | infra-capped."""
    if force:
        return "run"
    if ht.infra_count([r for r in records if r.get("dsh") == dsh], tip) >= ht.MAX_INFRA_PER_TIP:
        return "infra-capped"
    last = ht.last_terminal(records)
    if last is None or last.get("dsh") != dsh:
        return "run"
    if last.get("tip") == tip:
        return "unchanged"
    if changed is not None and ht.is_docs_only(changed):
        return "docs-only"
    age = now - datetime.fromisoformat(last["finished"]).timestamp()
    return "run" if age >= (RETEST_RED_S if last["state"] == "failure" else RETEST_GREEN_S) else "not-yet"


def verdict(rows: list[dict]) -> tuple[str, str, list[str], dict]:
    """(state, reason, failed checks, counts) from the guest's results file."""
    checks = [r for r in rows if r.get("check")]
    failures = [f"{r['check']}: {r.get('proves', '')} :: {r.get('reason', '')}"[:400] for r in checks if not r.get("ok")]
    counts = {"checks": len(checks), "failed": len(failures), "second_try": sum("first_try" in r for r in checks)}
    if not any(r.get("done") for r in rows):
        return "error", f"the checks stopped after {len(checks)}", failures, counts
    if not checks:
        return "error", "no check ran", failures, counts
    if failures:
        left_out = next((r.get("left_out") for r in rows if r.get("done")), None)
        return "failure", (f"{len(failures)} of {len(checks)} checks failed"
                           + (f"; left out: {', '.join(left_out)}" if left_out else "")), failures, counts
    return "success", f"{len(checks)} checks passed", failures, counts


# ---------------------------------------------------------------- the host side

def prune_stages(stages: Path, keep: int) -> None:
    """The newest `keep` staged installs stay; the rest, half-made ones first, go."""
    found = sorted((p for p in stages.glob("*") if p.is_dir()),
                   key=lambda p: ((p / "complete").exists(), p.stat().st_mtime), reverse=True)
    for old in found[keep:]:
        shutil.rmtree(old, ignore_errors=True)


def stage(ht, root: Path, worktree: Path, dsh: str, log_path: Path, live: dict) -> Path:
    """dsh and its Node, unpacked under the lane's root by the script sandbox-agent.sh uses."""
    stages = root / "stage"
    stages.mkdir(parents=True, exist_ok=True)
    prune_stages(stages, KEEP_STAGES - 1)
    with log_path.open("w") as log:
        proc = subprocess.Popen(["/bin/bash", str(worktree / "scripts/fixtures/dsh-stage.sh"), str(stages), dsh],
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=log, text=True, start_new_session=True)
        live["pid"] = proc.pid
        try:
            out, _ = proc.communicate(timeout=STAGE_TIMEOUT_S)
        except subprocess.TimeoutExpired:
            ht.kill_tree(proc.pid)
            proc.wait()
            live.pop("pid", None)
            raise RuntimeError(f"staging dsh passed {STAGE_TIMEOUT_S}s")
        live.pop("pid", None)  # a signal leaves it, for run_once to end npm with the run
    said = " ".join(log_path.read_text(errors="replace").split())[-300:]
    if proc.returncode == 3:
        raise DshRefusesNode(said)
    if proc.returncode != 0:
        raise RuntimeError(f"staging dsh exited {proc.returncode}: {said}")
    folder = Path(out.strip())
    os.utime(folder)
    return folder


GUEST_INSTALL = r'''
set -eu
lib=/usr/local/libexec/c11-sandbox
/usr/bin/sudo -n /bin/mkdir -p "$lib" /usr/local/bin
/usr/bin/sudo -n /bin/rm -rf "$lib/dsh"
/usr/bin/sudo -n /bin/mv "$HOME/c11-dsh-lane/dsh" "$lib/dsh"
/usr/bin/sudo -n /usr/bin/install -m 755 "$HOME/c11-sandbox/agents/dsh/dsh-shim.sh" "$lib/dsh-shim"
/usr/bin/sudo -n /bin/ln -sfn "$lib/dsh-shim" /usr/local/bin/dsh
app="$HOME/c11-dsh-lane/app/__APP__"
/usr/bin/xattr -dr com.apple.quarantine "$app" 2>/dev/null || true
# c11 refuses to start a Debug build without a tag. reload.sh --tag does the same two steps.
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier __BUNDLE_ID__" "$app/Contents/Info.plist"
/usr/bin/codesign --force --sign - --timestamp=none --generate-entitlement-der "$app"
'''

GUEST_RUN = r'''
set -eu
app="$HOME/c11-dsh-lane/app/__APP__"
socket=/tmp/c11-dsh-lane.sock log=/tmp/c11-dsh-lane.log
dsock="$HOME/Library/Application Support/c11/c11d-dsh-lane.sock"
sandbox_launch_app "$app" "$socket" "$log" /tmp/c11-dsh-lane.stdout "$dsock"
print -r -- "C11DSH app is up"
uid="$(id -u)" user="$(id -un)" rc=0
/usr/bin/sudo -n /bin/launchctl asuser "$uid" /usr/bin/sudo -n -u "$user" /usr/bin/env \
  HOME="$HOME" USER="$user" LOGNAME="$user" TMPDIR="${TMPDIR:-/tmp}" LC_ALL=en_US.UTF-8 \
  PATH="/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  GUEST_APP="$app" GUEST_SOCKET="$socket" GUEST_DSOCK="$dsock" GUEST_LOG="$log" DSH_EXPECTED=__DSH__ \
  /usr/bin/python3 -u "$HOME/c11-sandbox/agents/dsh/dsh-guest-checks.py" --results "$HOME/c11-dsh-lane/results.jsonl" </dev/null || rc=$?
print -r -- "C11DSH checks exit=$rc"
'''


def run_guest(ht, run_id: str, run_dir: Path, products: Path, staged: Path, worktree: Path, dsh: str,
              live: dict, timing: dict, root: Path) -> list[dict]:
    """The results rows. Fills `timing` as it goes. The guest is gone when this returns or raises."""
    def fill(text: str) -> str:
        return text.replace("__APP__", APP).replace("__BUNDLE_ID__", BUNDLE_ID).replace("__DSH__", shlex.quote(dsh))

    runtime = subprocess.run(["/bin/bash", "-c", 'source "$1"; sandbox_guest_runtime_zsh', "_",
                              str(worktree / "scripts" / "sandbox-common.sh")],
                             check=True, capture_output=True, text=True, timeout=30).stdout
    deadline = time.monotonic() + GUEST_TIMEOUT_S
    guest = guest_class(ht)("dsh-" + run_id, run_dir, live, root)
    timing["vm"] = guest.vm

    def step(fn, *args, cap: float | None = None, **kwargs):
        guest._check(deadline)
        return fn(*args, timeout=ht.budget(deadline, cap), **kwargs)

    results = run_dir / "results.jsonl"
    try:
        timing.update(guest.boot(deadline))
        ht.require_room_to_go_on()
        started = time.monotonic()
        step(guest.push, products, [APP], "c11-dsh-lane/app", excludes=("*.dSYM", "*.xctest"))
        step(guest.push, staged, ["dsh"], "c11-dsh-lane")
        fixtures = worktree / "scripts" / "fixtures"
        step(guest.push, fixtures, sorted(p.name for p in fixtures.glob("dsh-*")), "c11-sandbox/agents/dsh")
        step(guest.ssh, fill(GUEST_INSTALL), cap=120)
        timing["copy_seconds"] = round(time.monotonic() - started, 1)
        ht.require_room_to_go_on()
        started = time.monotonic()
        with (run_dir / "test.log").open("w") as out:
            step(guest.ssh, runtime + fill(GUEST_RUN), stdout=out)
        timing["test_seconds"] = round(time.monotonic() - started, 1)
        step(guest.pull, "c11-dsh-lane", results.name, run_dir, cap=60)
    finally:
        started = time.monotonic()
        try:
            guest.teardown()
        except (OSError, RuntimeError, subprocess.SubprocessError):
            if not guest.yielded:
                raise
        finally:
            timing["yielded"] = guest.yielded
            timing["teardown_seconds"] = round(time.monotonic() - started, 1)
    return ht.read_jsonl(results)


def clear_leftovers(ht, root: Path, events: Path) -> None:
    """Before the disk is looked at: a guest whose run was killed, and old results, may be what fills it."""
    ht.prune(root)
    ht.SANDBOX_ROOT.mkdir(parents=True, exist_ok=True)
    with (ht.SANDBOX_ROOT / "host-tests.run.lock").open("a+") as lock:
        try:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return  # the other lane holds it, and sweeps too
        ht.sweep_orphans(events)


def take_guest_turn(ht, events: Path, host=None):
    """(lock, None) once no guest runs and the other lane is idle, else (None, reason) after the wait.
    The lock is the host-app lane's own run lock: while it is held that lane starts nothing, and it
    is let go between looks, so waiting here never keeps that lane from its turn."""
    deadline = time.monotonic() + GUEST_WAIT_S
    ht.SANDBOX_ROOT.mkdir(parents=True, exist_ok=True)
    while True:
        lock = (ht.SANDBOX_ROOT / "host-tests.run.lock").open("a+")
        try:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            reason = "the host-app lane is running"
        else:
            ht.sweep_orphans(events)
            reason = ht.guest_gate(ht.running_vms(), ht.sandbox_activity_age(), ht.load_average(), ht.free_gib(ht.vm_folder()))
            if reason is None and host is not None and host.look() is not None:
                reason = f"build host: {host.waiting}"
            if reason is None:
                return lock, None
        lock.close()
        if time.monotonic() >= deadline:
            if host is not None:
                host.give_up()
            return None, reason
        time.sleep(min(GUEST_POLL_S, max(0.1, deadline - time.monotonic())))


# ---------------------------------------------------------------- run / health / stop

def run(root: Path, ref: str, force: bool, dry_run: bool) -> int:
    root = root.expanduser().resolve()
    state = root / "state"
    state.mkdir(parents=True, exist_ok=True)
    with (state / "lane.lock").open("a+") as mine:
        try:
            fcntl.flock(mine.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("skipped: another dsh lane run is going", flush=True)
            return 0
        return run_once(root, state, ref, force, dry_run)


def run_once(root: Path, state: Path, ref: str, force: bool, dry_run: bool) -> int:
    worktree = root / "worktree"
    if not (worktree / "scripts" / "c11-host-tests.py").exists():
        print(f"no c11 checkout at {worktree}: docs/c11-dsh-lane.md, Install", file=sys.stderr)
        return 1
    records_path, events, run_json = root / "records" / "runs.jsonl", state / "events.jsonl", state / "run.json"
    ht = load_host_lane(worktree)

    def event(name: str, **more) -> int:
        ht.append_jsonl(events, {"time": ht.now_iso(), "event": name, **more})
        ht.log(f"{name}: {more.get('reason') or more.get('error') or ''}")
        return 0

    try:
        worktree, tip = ht.prepare_worktree(root, ref)
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        event("prepare-failed", error=str(error))
        return 1
    ht = load_host_lane(worktree)  # the tested commit's own copy

    def on_signal(signum, _frame):
        raise ht.Abort(signum)

    live: dict = {}
    run_id = datetime.now().astimezone().strftime("%Y%m%dT%H%M%S") + "-" + uuid.uuid4().hex[:6]
    row: dict = {"run_id": run_id, "started": ht.now_iso(), "dry_run": dry_run, "tip": tip}
    records = ht.read_jsonl(records_path)
    turn = None
    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGALRM, on_signal)
    signal.alarm(RUN_TIMEOUT_S)
    try:
        if not dry_run:
            for pending in ht.board_pending(records):
                upto = records[:records.index(pending) + 1]
                later = [r for r in ht.counted(records[len(upto):]) if r.get("state") in ht.TERMINAL]
                ht.deliver(root, pending, upto, records_path, False, later[-1] if later else None)
            records = ht.read_jsonl(records_path)
        dsh, published = fetch_release()
        row.update(dsh=dsh, dsh_published=published)
        last = ht.last_terminal(records)
        changed = ht.changed_paths(worktree, last["tip"], tip) if last else None
        decision = decide(ht, records, dsh, tip, changed, force, time.time())
        if decision != "run":
            return event(decision, dsh=dsh, tip=tip)
        # Staging and building use the disk and the processor, so they wait for the same room a guest does.
        clear_leftovers(ht, root, events)
        reason = ht.guest_gate([], None, ht.load_average(), ht.free_gib(ht.vm_folder()))
        if reason:
            return event("deferred", dsh=dsh, tip=tip, reason=reason)
        run_dir = root / "results" / run_id
        run_dir.mkdir(parents=True)
        row["run_dir"] = str(run_dir)
        run_json.write_text(json.dumps({"pid": os.getpid(), "identity": ht.process_identity(os.getpid()), "run_id": run_id,
                                        "tip": tip, "dsh": dsh, "root": str(root), "vm": ht.VM_PREFIX + "dsh-" + run_id.lower()}))
        try:
            staged = stage(ht, root, worktree, dsh, run_dir / "stage.log", live)
        except DshRefusesNode as refusal:
            row.update(state="failure", reason="this release needs a newer Node than a guest gets", failures=[str(refusal)], counts={})
            return ht.finish(root, row, records, records_path, dry_run)
        ht.link_ghosttykit(worktree)
        os.environ["C11_RESERVE_JOB"] = "dsh-lane-build"  # the shared builder's wait, in this lane's name
        build = ht.build_for_testing(root, worktree, run_dir, live)
        row.update({k: build.get(k) for k in ("slot_wait_seconds", "build_seconds")})
        if build.get("deferred"):
            return event("deferred", dsh=dsh, tip=tip, reason=build["reason"])
        if not build["ok"]:
            # Main not compiling is the main backstop's to report; for this lane it is a run it couldn't do.
            row.update(state="error", reason=build["reason"], failures=[], counts={},
                       log_tail=Path(build["log"]).read_text(errors="replace").splitlines()[-10:])
            return ht.finish(root, row, records, records_path, dry_run)
        products = Path(build["products"]) / "Debug"
        if not (products / APP).is_dir():
            raise RuntimeError(f"the build left no {APP}")
        waited = time.monotonic()
        turn, reason = take_guest_turn(ht, events, ht.guest_reservation(worktree, "dsh-lane-guest", events))
        if turn is None:
            return event("deferred", dsh=dsh, tip=tip, reason=reason, after="build")
        row["guest_wait_seconds"] = round(time.monotonic() - waited, 1)
        timing: dict = {}
        rows: list[dict] = []
        fault = None
        try:
            rows = run_guest(ht, run_id, run_dir, products, staged, worktree, dsh, live, timing, root)
        except BlockingIOError as busy:
            return event("deferred", dsh=dsh, tip=tip, reason=str(busy), after="build")
        except (InterruptedError, TimeoutError, RuntimeError, OSError, subprocess.SubprocessError) as error:
            fault = error
        row.update(timing)
        if timing.get("yielded") or isinstance(fault, InterruptedError):
            row.update(state="yielded", reason="an owner's sandbox-up preempted the lane guest")
            ht.append_jsonl(records_path, row)
            ht.log(row["reason"])
            return 0
        if fault is not None:
            row.update(state="error", reason=f"guest: {fault}", failures=[], counts={})
        else:
            st, why, failures, counts = verdict(rows)
            row.update(state=st, reason=why, failures=failures, counts=counts)
        test_log = run_dir / "test.log"
        if row["state"] == "error" and test_log.exists():
            row["log_tail"] = test_log.read_text(errors="replace").splitlines()[-10:]
        return ht.finish(root, row, records, records_path, dry_run)
    except ht.Abort as stopped:
        return ht.record_abort(root, row, records, records_path, dry_run, stopped)
    except (OSError, RuntimeError, subprocess.SubprocessError, ValueError, AttributeError) as error:
        if "finished" in row:  # already recorded; never overwrite it
            ht.log(f"after recording: {error}")
            return 0 if row.get("state") == "success" else 1
        row.update(state="error", reason=f"setup: {error}", failures=[], counts={})
        return ht.finish(root, row, records, records_path, dry_run)
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGTERM, signal.SIG_DFL)
        if live.get("pid"):
            ht.kill_tree(live["pid"])
        if live.get("vm"):
            try:
                ht.delete_vm(live["vm"])
            except (OSError, RuntimeError, subprocess.SubprocessError):
                pass  # either lane's next run sweeps it
        run_json.unlink(missing_ok=True)
        if turn is not None:
            turn.close()


def health(root: Path) -> int:
    root = root.expanduser().resolve()
    ht = load_host_lane(root / "worktree")
    service = subprocess.run(["/bin/launchctl", "print", f"gui/{os.getuid()}/{LABEL}"], capture_output=True, text=True)
    print(f"service {LABEL}: " + next((line.strip() for line in service.stdout.splitlines()
                                       if line.strip().startswith("state =")), "not loaded"))
    installed = root / "bin" / "c11-dsh-lane.py"
    if installed.exists():
        print(f"installed sha256 {hashlib.sha256(installed.read_bytes()).hexdigest()}")
        main = subprocess.run(["/usr/bin/git", "-C", str(root / "worktree"), "show", "refs/remotes/origin/main:scripts/c11-dsh-lane.py"],
                              capture_output=True)
        print("main's     sha256 " + (hashlib.sha256(main.stdout).hexdigest() if main.returncode == 0 else "none"))
    run_json = root / "state" / "run.json"
    print("active run: " + (run_json.read_text().strip() if run_json.exists() else "none"))
    print("lane guests: " + (", ".join(c["vm"] for c in ht.read_claims() if c.get("root") == str(root)) or "none"))
    print("staged dsh: " + (", ".join(sorted(p.name for p in (root / "stage").glob("*"))) or "none"))
    events = ht.read_jsonl(root / "state" / "events.jsonl")
    print("last event: " + (json.dumps(events[-1], sort_keys=True) if events else "none"))
    rows = [r for r in ht.read_jsonl(root / "records" / "runs.jsonl") if "state" in r]
    print("last run: " + (json.dumps({k: rows[-1].get(k) for k in ("started", "dsh", "tip", "state", "reason", "counts")},
                                     sort_keys=True) if rows else "none"))
    return 0


def main(argv: list[str]) -> int:
    usage = __doc__[__doc__.index("    c11-dsh-lane.py run"):].rstrip()
    root, ref, force, dry = None, "main", False, False
    args = iter(argv[1:])
    command = next(args, "")
    for arg in args:
        if arg == "--root":
            root = Path(next(args, ""))
        elif arg == "--ref" and command == "run":
            ref = next(args, "")
        elif arg == "--force" and command == "run":
            force = True
        elif arg == "--dry-run" and command == "run":
            dry = True
        else:
            command = ""
    if command not in ("run", "health", "stop") or root is None or not re.fullmatch(r"[A-Za-z0-9._/-]+", ref):
        print("usage:\n" + usage, file=sys.stderr)
        return 2
    if command == "run":
        return run(root, ref, force, dry)
    if command == "health":
        return health(root)
    return load_host_lane(root.expanduser().resolve() / "worktree").stop(root)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
