#!/usr/bin/env python3
"""Hold the shared build host for one step of a release cut, and always let it go.

  release_hold.py start --state FILE --why TEXT --need N [--host H] [--seat S] [--parent PID]
  release_hold.py stop --state FILE

The build host is shared by several projects, and its reservation tool lets one of them hold it for a
release. `start` takes c11's hold, checks that N cores are free, and leaves a keeper behind that renews
the hold while the parent lives. `stop` lets it go. A parent that dies without calling `stop`, by Ctrl-C,
an error or a kill, is noticed by the keeper within seconds, and the hold is let go then. One hold lasts
LEASE_MINUTES, so even a machine that vanishes blocks nobody for longer than that.

Steps of one cut overlap (the stage run and the release check), and the tool knows one hold per project.
So a small registry on the build host names the steps holding it: the last one out releases. A c11 hold
that somebody took by hand before the first step is theirs, and stays.

`start` exits 0 when the step may go: held, or no reservation tool to ask (one line says so). It exits 75
with a numbered "Needs you" item when another project holds the host, or when the cores are short. It never
lowers the priority of anyone's work. C11_RELEASE_NEED_CORES replaces N for one run (0 goes ahead anyway).

`host ...` is the half that runs on the build host, from stdin over ssh; it needs nothing installed there.
"""
import argparse
import fcntl
import json
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import tempfile
import time
import uuid

PROJECT = "c11"
LEASE_MINUTES = 20
RENEW_SECONDS = 300.0
WATCH_SECONDS = 2.0
TOOL_SECONDS = 15.0       # one call of the tool
CORES_WAIT_SECONDS = 30   # a one-second sample can catch a spike, so the cores get this long
START_SECONDS = 200.0     # one whole trip to the build host for `start`: longer than its calls can add up to
TRIP_SECONDS = 90.0       # and for a renewal or a release
STOP_TRIES = 3
NOT_NOW = 75


def seconds(name, default):
    try:
        return float(os.environ[name])
    except (KeyError, ValueError):
        return default


def bounded(argv, limit, stdin=None):
    """(exit code, output), or (None, why). Never outlives `limit`, whatever the command starts."""
    with tempfile.TemporaryFile() as out:
        try:
            process = subprocess.Popen(argv, stdin=stdin or subprocess.DEVNULL, stdout=out,
                                       stderr=subprocess.STDOUT, start_new_session=True,
                                       # The tool runs iostat and lsof by name.
                                       env=dict(os.environ, PATH=os.environ.get("PATH", "/usr/bin:/bin") + ":/usr/sbin:/sbin"))
        except OSError as error:
            return None, str(error)
        try:
            code = process.wait(timeout=limit)
        except BaseException as error:
            try:
                os.killpg(process.pid, signal.SIGKILL)  # this call's own session
            except OSError:
                pass
            if not isinstance(error, subprocess.TimeoutExpired):
                raise
            return None, f"no answer in {limit:g} s"
        out.seek(0)
        return code, out.read().decode(errors="replace").strip()


# ---------------------------------------------------------------- on the build host

class Registry:
    """The release steps holding the host now, under one lock."""

    def __init__(self):
        self.path = Path(os.environ.get("C11_RELEASE_HOLD_REGISTRY")
                         or Path.home() / ".local/state/c11/release-hold.json")

    def __enter__(self):
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.lock = self.path.with_suffix(".lock").open("a")
        deadline = time.monotonic() + 40
        while True:
            try:
                fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() > deadline:
                    raise RuntimeError("the release-hold registry is busy")
                time.sleep(0.05)
        try:
            data = json.loads(self.path.read_text())
        except (OSError, ValueError):
            data = {}
        now = time.time()
        # {step id: {"until", "why", "seat"}}; a hold taken by hand is kept the same way, beside them.
        self.steps = {k: v for k, v in data.get("steps", {}).items() if v["until"] > now}
        # A step that was let go must not hold again, by a `start` or a renewal that arrives late.
        self.gone = {k: v for k, v in data.get("gone", {}).items() if v > now}
        by_hand = data.get("by_hand")
        self.by_hand = by_hand if by_hand and by_hand["until"] > now else None
        return self

    def notice(self, hold):
        """A c11 hold that ends later than any step's was taken, or made longer, by hand: remember it."""
        known = [entry["until"] for entry in (*self.steps.values(), self.by_hand) if entry]
        if hold and hold["until"] > max(known, default=0) + 60:
            self.by_hand = hold

    def last(self):
        """Whoever else needs the host the longest, or None."""
        others = [entry for entry in (*self.steps.values(), self.by_hand) if entry]
        return max(others, key=lambda entry: entry["until"], default=None)

    def __exit__(self, *_):
        temporary = self.path.with_suffix(".tmp")
        temporary.write_text(json.dumps({"steps": self.steps, "gone": self.gone, "by_hand": self.by_hand}) + "\n")
        os.replace(temporary, self.path)
        self.lock.close()


class Tool:
    def __init__(self, path):
        self.path = os.path.expanduser(path)

    def call(self, *args, limit=TOOL_SECONDS):
        return bounded([self.path, *args], limit)

    def ours(self):
        """c11's own hold as it stands, or None."""
        code, text = self.call("status", "--json")
        try:
            hold = json.loads(text)["hold"] if code == 0 else None
            if hold and hold["project"] == PROJECT:
                return {"until": float(hold["until"]), "why": hold.get("why") or "by hand", "seat": hold.get("seat") or "c11"}
        except (ValueError, KeyError, TypeError):
            pass
        return None

    def hold(self, why, seat, minutes):
        return self.call("hold", "--project", PROJECT, "--why", why, "--seat", seat, "--minutes", str(minutes))


def join(tool, registry, a):
    """Take or renew the hold for this step, never shortening a longer one; (exit code, text)."""
    hold = tool.ours()
    registry.notice(hold)
    code, text = 0, "held already, for longer than this step asks"
    if not hold or hold["until"] < time.time() + a.minutes * 60:
        code, text = tool.hold(a.why, a.seat, a.minutes)
    if code == 0:
        # A little past the hold itself, so what a dead step leaves is never taken for a hold by hand.
        registry.steps[a.id] = {"until": time.time() + a.minutes * 60 + 30, "why": a.why, "seat": a.seat}
    return code, text


def host_take(tool, a):
    if not os.access(tool.path, os.X_OK):
        return {"result": "skipped", "text": "no reservation tool on the build host"}
    with Registry() as registry:
        if a.id in registry.gone:
            return {"result": "skipped", "text": "this step was let go already"}
        first = not registry.steps
        code, text = join(tool, registry, a)
        if code == 3:
            return {"result": "refused", "text": text}
        if code != 0:
            return {"result": "skipped", "text": f"the reservation tool failed: {text or 'exit %s' % code}"[:300]}
    # Only the first step asks for cores: the next ones would count this cut's own work against it.
    if first and a.need > 0:
        code, said = tool.call("gate", "--project", PROJECT, "--need", f"{a.need:g}", "--wait",
                               str(int(seconds("C11_RELEASE_CORES_WAIT_S", CORES_WAIT_SECONDS))), limit=TOOL_SECONDS + 60)
        if code == 4:
            exclude = ["--exclude", str(a.exclude)] if a.exclude else []
            code, asked = tool.call("ask", "--project", PROJECT, "--need", f"{a.need:g}", *exclude, limit=TOOL_SECONDS * 2)
            host_drop(tool, a)
            return {"result": "short", "text": asked if code == 0 and asked else said}
    return {"result": "held", "text": text}


def host_renew(tool, a):
    """Also takes the hold back when it ran out, after a sleep or a `start` that never got through."""
    with Registry() as registry:
        if a.id in registry.gone:
            return {"result": "gone", "text": "this step was let go already"}
        code, text = join(tool, registry, a)
        return {"result": "held" if code == 0 else "lost", "text": text}


def host_drop(tool, a):
    with Registry() as registry:
        registry.gone[a.id] = time.time() + 3600
        if a.id not in registry.steps:
            return {"result": "released", "text": "this step holds nothing"}
        registry.notice(tool.ours())
        mine = registry.steps.pop(a.id)
        rest = registry.last()
        if rest is None:
            code, text = tool.call("release", "--project", PROJECT)
        else:
            # What is left ends when it would have ended without this step.
            minutes = max(1, int((rest["until"] - time.time() + 59) // 60))
            code, text = tool.hold(rest["why"], rest["seat"], minutes)
            text = f"let go; c11 still holds the build host for: {rest['why']}"
        if code not in (0, 3):  # 3: another project has it, so there is nothing of ours to let go
            registry.steps[a.id] = mine  # still ours to let go: the caller tries again
            return {"result": "failed", "text": text}
        return {"result": "released", "text": text}


def host_main(argv):
    parser = argparse.ArgumentParser(prog="release_hold.py host")
    parser.add_argument("op", choices=("take", "renew", "drop"))
    parser.add_argument("--id", required=True)
    parser.add_argument("--why", default="release cut")
    parser.add_argument("--seat", default="c11-release")
    parser.add_argument("--minutes", type=int, default=LEASE_MINUTES)
    parser.add_argument("--need", type=float, default=0)
    parser.add_argument("--exclude", type=int, default=0)
    parser.add_argument("--tool", default="~/.local/bin/atlas-reserve")
    a = parser.parse_args(argv)
    answer = {"take": host_take, "renew": host_renew, "drop": host_drop}[a.op](Tool(a.tool), a)
    print("C11_RELEASE_HOLD " + json.dumps(answer), flush=True)
    return 0


# ---------------------------------------------------------------- where the cut runs

def trip(state, op, limit, *more):
    """One host operation; an unreachable host is an answer too."""
    argv = ["host", op, "--id", state["id"], "--why", state["why"], "--seat", state["seat"], *more]
    if os.environ.get("C11_BUILD_HOST_RESERVE"):
        argv += ["--tool", os.environ["C11_BUILD_HOST_RESERVE"]]
    if state["host"] == "local":
        code, text = bounded([sys.executable, os.path.abspath(__file__), *argv], limit)
    else:
        with open(__file__, "rb") as script:
            code, text = bounded(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "LogLevel=ERROR",
                                  state["host"], shlex.join(["python3", "-", *argv])], limit, stdin=script)
    for line in reversed(text.splitlines()):
        if line.startswith("C11_RELEASE_HOLD "):
            try:
                return json.loads(line.split(" ", 1)[1])
            except ValueError:
                break
    return {"result": "unreachable", "text": (text or f"exit {code}")[-300:]}


def note(text):
    print(f"  [release-hold] {text}", flush=True)


def needs_you(items):
    print("\nNeeds you:")
    for number, item in enumerate(items, 1):
        print(f"{number}. {item}")
    sys.stdout.flush()


def read_state(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return None


def let_go(path, state):
    """Release, then forget. The state file stays when the host can't be told, so the keeper goes on trying."""
    answer = {}
    for attempt in range(STOP_TRIES):
        if attempt:
            time.sleep(2)
        answer = trip(state, "drop", TRIP_SECONDS)
        if answer["result"] == "released":
            if (read_state(path) or {}).get("id") == state["id"]:
                Path(path).unlink(missing_ok=True)
            return answer
    return answer


def start(a):
    need = seconds("C11_RELEASE_NEED_CORES", a.need)
    path = Path(a.state).absolute()
    path.parent.mkdir(parents=True, exist_ok=True)
    state = {"id": uuid.uuid4().hex, "host": a.host, "why": a.why, "seat": a.seat}
    path.write_text(json.dumps(state) + "\n")  # before the trip, so `stop` can undo one that was cut short
    more = ["--minutes", str(LEASE_MINUTES), "--need", f"{need:g}"]
    if a.host == "local":
        more += ["--exclude", str(a.parent)]
    answer = trip(state, "take", START_SECONDS, *more)
    result, text = answer["result"], answer["text"]
    if result in ("refused", "short"):
        path.unlink(missing_ok=True)
        if result == "refused":
            needs_you([f"The release step \"{a.why}\" has not started, because another project holds the build host: {text}\n"
                       "   Wait until that ends and run the same command again (recommended), or settle it with that project."])
        else:
            needs_you([f"The release step \"{a.why}\" has not started, because the build host is short of cores. {text}\n"
                       "   After a yes and the bump, or once that work ends, run the same command again. To start on fewer cores,"
                       " run it with C11_RELEASE_NEED_CORES=0."])
        return NOT_NOW
    if result == "skipped":
        note(f"reservation skipped, going ahead: {text}")
        return 0
    # An unreachable host may have taken the hold without our hearing of it, and may come back.
    with path.with_suffix(".log").open("a") as log:
        subprocess.Popen([sys.executable, os.path.abspath(__file__), "keep", "--state", str(path), "--parent", str(a.parent),
                          *(["--held"] if result == "held" else [])],
                         stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
    if result == "held":
        note(f"{text} (renewed while this runs)")
    else:
        note(f"reservation skipped, going ahead: the build host gave no answer ({text}). Its hold is tried again while this runs")
    return 0


def stop(a):
    state = read_state(a.state)
    if state is None:
        return 0
    answer = let_go(a.state, state)
    try:
        lost = " renew: lost: " in Path(a.state).with_suffix(".log").read_text()
    except OSError:
        lost = False
    if lost:
        note(f"another project held the build host for part of this run: {Path(a.state).with_suffix('.log')}")
    if answer["result"] == "released":
        note(answer["text"])
    else:
        note(f"could not let go of the build host ({answer['text']}); the hold ends by itself within {LEASE_MINUTES} minutes")
    return 0


def alive(pid):
    code, text = bounded(["ps", "-o", "stat=", "-p", str(pid)], 10)
    return code is None or bool(text.strip()) and not text.strip().startswith("Z")


def keep(a):
    """Renew while the parent lives; let go when it dies. Ends when `stop` has removed the state file."""
    state = read_state(a.state)
    if state is None:
        return 0

    def say(text):
        print(time.strftime("%Y-%m-%d %H:%M:%S ") + text, flush=True)

    say(f"keeping \"{state['why']}\" for pid {a.parent}")
    every = seconds("C11_RELEASE_RENEW_S", RENEW_SECONDS)
    renewed = time.monotonic() - (0 if a.held else every)
    while (read_state(a.state) or {}).get("id") == state["id"]:
        if not alive(a.parent):
            say(f"pid {a.parent} is gone: letting go")
            answer = let_go(a.state, state)
            say(f"{answer['result']}: {answer['text']}")
            if answer["result"] == "released" or time.monotonic() - renewed > LEASE_MINUTES * 60:
                return 0  # let go, or the hold has ended by itself
            time.sleep(10)
            continue
        if time.monotonic() - renewed >= every:
            answer = trip(state, "renew", TRIP_SECONDS)
            say(f"renew: {answer['result']}: {answer['text']}")
            if answer["result"] == "gone":
                return 0
            # An unreachable host is tried again soon; the lease outlasts several misses.
            renewed = time.monotonic() if answer["result"] == "held" else time.monotonic() - every + min(every, 30)
        time.sleep(seconds("C11_RELEASE_WATCH_S", WATCH_SECONDS))
    return 0


def main():
    if sys.argv[1:2] == ["host"]:
        return host_main(sys.argv[2:])
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="mode", required=True)
    s = sub.add_parser("start")
    s.add_argument("--state", required=True)
    s.add_argument("--why", required=True)
    s.add_argument("--need", type=float, required=True)
    s.add_argument("--host", default="local")
    s.add_argument("--seat", default=os.environ.get("C11_RELEASE_SEAT") or "c11-release")
    s.add_argument("--parent", type=int, default=os.getppid())
    for name in ("stop", "keep"):
        s = sub.add_parser(name)
        s.add_argument("--state", required=True)
    s.add_argument("--parent", type=int, required=True)
    s.add_argument("--held", action="store_true", help="start took the hold; without it, try at once")
    a = parser.parse_args()
    return {"start": start, "stop": stop, "keep": keep}[a.mode](a)


if __name__ == "__main__":
    sys.exit(main())
