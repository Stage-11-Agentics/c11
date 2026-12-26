#!/usr/bin/python3
"""adopted.py before|after <json of guest.py's arguments>: a Mac that came to 2.0 from c11h.

scripts/c11-2.0-migration-e2e/run.sh has made the world (stand-in agents across cores and hidden
workspaces under c11h, adopted by an older 2.0) and left the older 2.0 running on it.

before  run beside that app: puts the recording stand-in for claude on PATH, takes a snapshot set, and
        records the workspaces and every stand-in's processes. Writes world-made.json.
after   typed into a terminal of the updated app: the e2e's own checks on the new version, the recorded
        processes, the journal, the snapshots, and an agent launched with a prompt. Writes world-after.json.
"""
import json
import os
import subprocess
import sys
import time

VERB, ARGS = sys.argv[1], json.loads(sys.argv[2])
C, OUT = ARGS["app"] + "/Contents/Resources/bin/c11", ARGS["out"]
SUPPORT = os.path.expanduser("~/Library/Application Support")
E2E, WORLD, VERDICTS = "/tmp/mig-guest.py", "/tmp/migw", "/tmp/migw-results"
STANDIN = "/usr/local/bin/claude"


def run(*args, timeout=60, env=None):
    p = subprocess.run([C, *args], capture_output=True, text=True, timeout=timeout, env={**os.environ, **(env or {})})
    with open(f"{OUT}/world-commands.log", "a") as f:
        f.write(f"$ c11 {' '.join(args)}\n  rc={p.returncode} out={p.stdout.strip()[:600]!r} err={p.stderr.strip()[:300]!r}\n")
    return p


def write(name, value):
    with open(f"{OUT}/{name}.new", "w") as f:
        json.dump(value, f, indent=1)
    os.replace(f"{OUT}/{name}.new", f"{OUT}/{name}")


def started(pid):
    """When this pid started, so a reused pid is not taken for the same process."""
    return subprocess.run(["/bin/ps", "-p", str(pid), "-o", "lstart="], capture_output=True, text=True).stdout.strip()


def snapshots(env=None):
    p = run("list-snapshots", "--json", env=env)
    d = json.loads(p.stdout)
    return {str(s.get("snapshot_id") or s.get("id")) for s in (d.get("snapshots", d) if isinstance(d, dict) else d)}


def before():
    socket = SUPPORT + "/c11/c11.sock"
    env = {"C11_SOCKET": socket, "C11_SOCKET_PATH": socket}
    if not os.path.exists(STANDIN):
        with open("/tmp/claude-standin", "w") as f:
            f.write("#!/bin/bash\n# Records how it was started, then waits as an agent does.\n"
                    "/usr/bin/python3 -I -c 'import json, sys; print(json.dumps(sys.argv[1:]))' \"$@\" >> /tmp/claude-standin.log\n"
                    "echo CLAUDE-STANDIN; exec /bin/sleep 88880\n")
        subprocess.run(["/usr/bin/sudo", "-n", "/bin/mkdir", "-p", os.path.dirname(STANDIN)], check=True)
        subprocess.run(["/usr/bin/sudo", "-n", "/usr/bin/install", "-m", "755", "/tmp/claude-standin", STANDIN], check=True)
    p = run("snapshot", "--all", "--json", env=env)
    if p.returncode:
        sys.exit("snapshot --all on the older version: " + p.stderr[:200])
    t = json.loads(run("--id-format", "both", "tree", "--all", "--json", env=env).stdout)
    agents = json.load(open(WORLD + "/record.json"))["agents"]
    pids = sorted({int(a[k]) for a in agents for k in ("shell_pid", "agent_pid") if a.get(k)})
    write("standins.json", {str(p): started(p) for p in pids})
    write("snapshots-before.json", sorted(snapshots(env)))
    names = [w["title"] for win in t["windows"] for w in win["workspaces"]]
    write("world-made.json", {"workspaces": names, "standins": len(agents), "processes": len(pids)})
    print(f"{len(names)} workspaces, {len(agents)} stand-ins")


def after():
    checks = []

    def check(name, ok, seen=""):
        checks.append({"check": "adopted: " + name, "ok": bool(ok), "seen": str(seen)[:300]})

    # The e2e's checks, in its own order: checkjournalstate changes the panel it reads.
    for verb, label in (("check", "after-update"), ("checkjournalstate", "journal-state"), ("checkprompt", "launch-prompt"), ("checkmessages", "messages-page")):
        p = subprocess.run(["/usr/bin/python3", "-u", E2E, verb, "app=" + ARGS["app"], f"label={label}-new", "run=" + ARGS["run"]],
                           capture_output=True, text=True, timeout=120)
        with open(f"{OUT}/e2e-{verb}.log", "w") as f:
            f.write(p.stdout + p.stderr)
        try:
            v = json.load(open(f"{VERDICTS}/{label}-new.json"))["assertions"]
            wrong = [k for k, ok in v.items() if ok is not True]
            check(f"the e2e's {verb}", p.returncode == 0 and v and not wrong, f"{len(v) - len(wrong)} of {len(v)}" + (f", not {wrong}" if wrong else ""))
        except (OSError, ValueError, KeyError) as e:
            check(f"the e2e's {verb}", False, f"exit {p.returncode}, no verdict ({type(e).__name__}): {p.stdout.strip()[-150:]}")

    was = json.load(open(f"{OUT}/standins.json"))
    gone = [p for p, when in was.items() if not when or started(p) != when]
    check("every stand-in and its shell is the same process", was and not gone, f"{len(was) - len(gone)} of {len(was)} alive")

    p = run("journal", "export")
    check("journal export", p.returncode == 0 and p.stdout.strip(), f"rc {p.returncode}, {len(p.stdout.splitlines())} rows")
    p = run("agents", "--json")
    check("agents --json", p.returncode == 0, f"rc {p.returncode}")

    old = set(json.load(open(f"{OUT}/snapshots-before.json")))
    listed = snapshots()
    p = run("snapshot", "--all", "--json")
    check("the older version's snapshots are listed, and new ones join them", old and old <= listed and p.returncode == 0 and len(snapshots()) > len(listed),
          f"{len(old)} before, {len(listed)} listed, {len(snapshots())} after a new set")

    prompt = "Reply with the single word ready."
    p = run("launch-agent", "--type", "claude-code", "--prompt", prompt, "--json")
    try:
        d = json.loads(p.stdout)
        staged = d.get("prompt_file") or (d.get("result") or {}).get("prompt_file") or ""
    except ValueError:
        staged = ""
    folder = SUPPORT + "/c11h/runtime/launch-prompts/"
    check("launch-agent keeps its prompt in the adopted folder, through no link",
          staged.startswith(folder) and os.path.realpath(staged) == staged and open(staged).read().rstrip("\n") == prompt, staged or p.stderr[:200])
    end = time.time() + 20
    named = False
    while time.time() < end and not named:
        time.sleep(0.4)
        named = any(staged and staged in open(f).read() for f in ("/tmp/claude-standin.log", WORLD + "/claude-ledger.jsonl") if os.path.exists(f))
    check("the launched agent was given that prompt file", named, os.path.basename(staged))
    write("world-after.json", checks)


{"before": before, "after": after}[VERB]()
