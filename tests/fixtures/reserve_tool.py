#!/usr/bin/env python3
"""Stand-in for the build host's reservation tool: same commands, output shapes and exit codes, driven by files.

RESERVE_STUB names a folder. `hold.json` is the hold ({"project", "until", ...}), `free` the free cores
(24 without the file), `hang` makes every call sleep behind a child that keeps the output open, and
`broken` makes every call exit 1. Each call is appended to `calls`, one JSON argv per line, and `path`
keeps the last call's PATH. `silent-hold` takes a hold and then never answers; `stuck-release` makes a
release fail, and `no-status` a status.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(os.environ["RESERVE_STUB"])


def value(argv, name, default=None):
    return argv[argv.index(name) + 1] if name in argv else default


def main(argv):
    with (ROOT / "calls").open("a") as calls:
        calls.write(json.dumps(argv) + "\n")
    (ROOT / "path").write_text(os.environ["PATH"])
    if (ROOT / "hang").exists():
        subprocess.call(["sleep", "60"])
    if (ROOT / "broken").exists():
        print("Traceback: broken")
        return 1
    path = ROOT / "hold.json"
    try:
        hold = json.loads(path.read_text())
        hold = hold if hold["until"] > time.time() else None
    except (OSError, ValueError):
        hold = None
    try:
        free = float((ROOT / "free").read_text())
    except (OSError, ValueError):
        free = 24.0
    command, project = argv[0], value(argv, "--project", "")
    other = hold is not None and hold["project"] != project
    if command == "status":
        if (ROOT / "no-status").exists():
            return 1
        print(json.dumps({"hold": hold, "free_cores": free, "cores": 24, "top": []}))
        return 0
    if command == "gate":
        deadline = time.time() + float(value(argv, "--wait", 0))
        need = float(value(argv, "--need", 8))
        while not other and free < need and time.time() < deadline:
            time.sleep(0.05)
            free = float((ROOT / "free").read_text())
        if other:
            print(f"wait: held by {hold['project']}")
            return 3
        if free < need:
            print(f"{free} free cores, needs {need}")
            return 4
        print(f"go: {free} free cores, " + (f"held by {project}" if hold else "no hold"))
        return 0
    if command == "hold":
        if other:
            print(f"refused: held by {hold['project']}")
            return 3
        path.write_text(json.dumps({"project": project, "why": value(argv, "--why"), "seat": value(argv, "--seat"),
                                    "until": time.time() + 60 * float(value(argv, "--minutes", 60))}))
        if (ROOT / "silent-hold").exists():
            time.sleep(60)
        print(("renewed: " if hold else "held: ") + "held by " + project)
        return 0
    if command == "release":
        if other:
            print("not yours")
            return 3
        if (ROOT / "stuck-release").exists():
            print("stuck")
            return 1
        path.unlink(missing_ok=True)
        print("released" if hold else "no hold to release")
        return 0
    if command == "ask":
        print(f"{project} is waiting for {value(argv, '--need')} free cores and has {free}. Bump them? Reply 'bump'.")
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
