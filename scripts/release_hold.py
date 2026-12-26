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
So a small registry on the build host names the steps holding it: the last one out releases. Every hold a
step takes carries its id in the reason, "(step 1a2b3c4d)". A c11 hold without one was taken by hand: a
step never lets it go or shortens it, and one that had to cover a shorter hold by hand puts it back.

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
import re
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
        # {step id: {"until", "why", "seat"}}
        self.steps = {k: v for k, v in data.get("steps", {}).items() if v["until"] > now}
        # A step that was let go must not hold again, by a `start` or a renewal that arrives late.
        self.gone = {k: v for k, v in data.get("gone", {}).items() if v > now}
        # The hold by hand that a step's longer one covers now, in the same shape.
        covered = data.get("covered")
        self.covered = covered if covered and covered["until"] > now else None
        return self

    def last(self):
        """Whoever else needs the host the longest, or None."""
        others = [entry for entry in (*self.steps.values(), self.covered) if entry]
        return max(others, key=lambda entry: entry["until"], default=None)

    def __exit__(self, *_):
        temporary = self.path.with_suffix(".tmp")
        temporary.write_text(json.dumps({"steps": self.steps, "gone": self.gone, "covered": self.covered}) + "\n")
        os.replace(temporary, self.path)
        self.lock.close()


class Tool:
    def __init__(self, path):
        self.path = os.path.expanduser(path)

    def call(self, *args, limit=None):
        return bounded([self.path, *args], limit or seconds("C11_RELEASE_TOOL_S", TOOL_SECONDS))

    def ours(self):
        """(whether the tool answered, c11's own hold or None)"""
        code, text = self.call("status", "--json")
        try:
            hold = json.loads(text)["hold"] if code == 0 else False
            if hold and hold["project"] == PROJECT:
                return True, {"until": float(hold["until"]), "why": hold.get("why") or "", "seat": hold.get("seat") or "c11"}
            return hold is not False, None
        except (ValueError, KeyError, TypeError):
            return False, None

    def hold(self, why, seat, minutes):
        return self.call("hold", "--project", PROJECT, "--why", why, "--seat", seat, "--minutes", str(minutes))


def marked(why, step):
    return f"{why} (step {step[:8]})"


def by_hand(hold):
    return bool(hold) and not re.search(r"\(step [0-9a-f]{8}\)$", hold["why"])


def join(tool, registry, a):
    """Take or renew the hold for this step, never shortening one taken by hand; (exit code, text)."""
    answered, hold = tool.ours()
    if not answered:
        # A hold by hand may be there, so touch nothing; but another project's still stops the cut.
        code, text = tool.call("gate", "--project", PROJECT, "--need", "0")
        return (3, text) if code == 3 else (None, "the reservation tool gave no answer")
    if hold is None or by_hand(hold):
        registry.covered = None  # its owner let it go, or has just set it anew
    entry = {"until": time.time() + a.minutes * 60 + 30, "why": marked(a.why, a.id), "seat": a.seat}
    if by_hand(hold) and hold["until"] >= time.time() + a.minutes * 60:
        code, text = 0, f"c11 holds it already, for: {hold['why']}"
    else:
        if by_hand(hold):
            registry.covered = hold  # first, because the tool may take ours and then not answer
        code, text = tool.hold(entry["why"], a.seat, a.minutes)
    if code == 0:
        registry.steps[a.id] = entry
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
        if code is None:  # it may have taken the hold before it went silent, so a keeper has to look after it
            return {"result": "unreachable", "text": text}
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
        return {"result": {0: "held", 3: "lost"}.get(code, "unreachable"), "text": text}


def host_drop(tool, a):
    if not os.access(tool.path, os.X_OK):
        return {"result": "released", "text": "no reservation tool on the build host"}
    with Registry() as registry:
        registry.gone[a.id] = time.time() + 3600
        answered, hold = tool.ours()
        if not answered:
            return {"result": "failed", "text": "the reservation tool gave no answer"}
        mine = registry.steps.pop(a.id, None)
        if mine is None and not (hold and hold["why"].endswith(f"(step {a.id[:8]})")):
            return {"result": "released", "text": "this step holds nothing"}
        if hold is None or by_hand(hold):
            # Nobody's, or somebody's own: either way there is nothing of a step's to let go.
            registry.covered = None
            return {"result": "released", "text": f"let go; c11 still holds the build host for: {hold['why']}" if hold else "released"}
        rest = registry.last()
        if rest is None:
            code, text = tool.call("release", "--project", PROJECT)
        else:
            # What is left ends when it would have ended without this step.
            code, text = tool.hold(rest["why"], rest["seat"], max(1, int((rest["until"] - time.time() + 59) // 60)))
            text = f"let go; c11 still holds the build host for: {rest['why']}" if code == 0 else text
        if code not in (0, 3):  # 3: another project has it, so there is nothing of ours to let go
            return {"result": "failed", "text": text}  # the mark on the hold brings the next try back here
        if rest is registry.covered:
            registry.covered = None  # back in its owner's hands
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
            time.sleep(seconds("C11_RELEASE_RETRY_S", 2))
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
    def keeper(*more):
        with path.with_suffix(".log").open("a") as log:
            subprocess.Popen([sys.executable, os.path.abspath(__file__), "keep", "--state", str(path),
                              "--parent", str(a.parent), *more],
                             stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)

    if result in ("refused", "short"):
        # Short of cores, the host has let the hold go already; make sure of it, or leave a keeper to.
        if result == "refused":
            path.unlink(missing_ok=True)
        elif let_go(path, state)["result"] != "released":
            keeper("--held")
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
    keeper(*(["--held"] if result == "held" else []))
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

    say(f"keeper {os.getpid()}: \"{state['why']}\" for pid {a.parent}")
    every = seconds("C11_RELEASE_RENEW_S", RENEW_SECONDS)
    renewed = time.monotonic() - (0 if a.held else every)
    ending = None
    while (read_state(a.state) or {}).get("id") == state["id"]:
        if ending is None and not alive(a.parent):
            ending = f"pid {a.parent} is gone"
        if ending:
            say(f"{ending}: letting go")
            answer = let_go(a.state, state)
            say(f"{answer['result']}: {answer['text']}")
            if answer["result"] == "released" or time.monotonic() - renewed > LEASE_MINUTES * 60:
                return 0  # let go, or the hold has ended by itself
            time.sleep(seconds("C11_RELEASE_RETRY_S", 2) * 5)
            continue
        if time.monotonic() - renewed >= every:
            answer = trip(state, "renew", TRIP_SECONDS)
            say(f"renew: {answer['result']}: {answer['text']}")
            if answer["result"] == "gone":  # `stop` ran; the state file says it could not finish
                ending = "stop did not finish"
                continue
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
