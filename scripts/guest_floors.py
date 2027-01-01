#!/usr/bin/env python3
"""When a sandbox guest may start on the Tart host: the free space it needs, and the hours it may not.

Every starter asks here: sandbox-up.sh, c11-guest-image.sh, the lanes and release-check.py.

A clone grows while it runs and shares its disk with every other guest, so starting one takes more
room than going on with one that is already up, and a second guest beside a running one takes more
still. Only an owner's guest starts beside another; the lanes run one at a time. And from 2 to 6 AM,
host local time, the host rebuilds its Spotlight index, which takes another 15 to 29 GB while it runs.

    guest_floors.py start|go-on|second     a floor, in GiB
    guest_floors.py window HOUR            exit 0 when that hour (0-23) is inside the window, else 1
    guest_floors.py check [--allow-second] [--lanes-yield] [--ignore REASON]
        on the Tart host: may a guest start now? One line; exit 0 yes, 1 no, 2 it could not tell.
        It reads only. --lanes-yield leaves out the lanes' guests, which give way to an owner's.

sandbox-common.sh sends this file to the host as text: standard library only, Python 3.9, ASCII.
"""
import argparse
import os
import shutil
import subprocess
import sys

START_GIB = 50  # free space needed to start a guest
GO_ON_GIB = 40  # free space needed to go on with a guest that is up
SECOND_GIB = 60  # free space needed to start a second guest while the first runs
WINDOW_HOURS = (2, 6)  # the nightly reindex, host local time: from the first hour up to the second
LANE_PREFIX = "c11-ht-"


def in_window(hour: int) -> bool:
    return WINDOW_HOURS[0] <= hour < WINDOW_HOURS[1]


def floor_refusal(free: float, second: bool = False):
    """Why this much free space (GiB) is too little to start a guest, or None."""
    floor, what = (SECOND_GIB, "for a second guest") if second else (START_GIB, "to start a guest")
    return None if free >= floor else f"{int(free)} GiB free, {floor} needed {what}"


def window_refusal(hour: int):
    """Why no guest starts at this hour of the host's day, or None."""
    if not in_window(hour):
        return None
    return (f"it is past {hour} AM on the Tart host, and no guest starts from {WINDOW_HOURS[0]} to {WINDOW_HOURS[1]} AM, "
            "while it rebuilds its Spotlight index")


def refusal(free: float, hour: int, second: bool = False):
    """Every rule that stops a start, in one line, or None. The one decision all starters share."""
    return "; ".join(why for why in (window_refusal(hour), floor_refusal(free, second)) if why) or None


def host_hour() -> int:
    """The hour on this machine's own clock, whatever TZ the caller carries."""
    env = {k: v for k, v in os.environ.items() if k != "TZ"}
    return int(subprocess.run(["/bin/date", "+%H"], env=env, capture_output=True, text=True, check=True).stdout)


def up_guests(tart: str) -> list:
    """The VMs that are not stopped; a suspended one still holds a slot."""
    out = subprocess.run([tart, "list"], capture_output=True, text=True, timeout=60, check=True).stdout
    rows = [line.split() for line in out.splitlines()]
    return [f[1] for f in rows if len(f) > 2 and f[0] != "Source" and f[-1] != "stopped"]


def check(args) -> int:
    if args.ignore is not None and not args.ignore.strip():
        raise ValueError("the override needs a reason")
    real = shutil.which("tart") or "/opt/homebrew/bin/tart"
    if args.state and os.path.realpath(args.tart or real) == os.path.realpath(real):
        raise ValueError("--state is only for a stand-in tart")
    up = up_guests(args.tart or real)
    if args.lanes_yield:
        up = [vm for vm in up if not vm.startswith(LANE_PREFIX)]
    if args.state:
        free, hour = float(args.state.split(",")[0]), int(args.state.split(",")[1])
    else:
        free, hour = shutil.disk_usage("/").free / (1 << 30), host_hour()
    if len(up) >= 2:
        print(f"refused: two guests are already running ({', '.join(up)}), and macOS allows two")
        return 1
    if up and not args.allow_second:
        print(f"refused: a guest is already running ({up[0]}); --allow-second starts one beside it")
        return 1
    why = refusal(free, hour, bool(up))
    if why and args.ignore is None:
        print(f'refused: {why}. To start it anyway: --ignore-floors "<reason>"')
        return 1
    if why:
        print(f"allowed by --ignore-floors ({args.ignore.strip()}), over: {why}")
        return 0
    unused = f"; --ignore-floors was not needed ({args.ignore.strip()})" if args.ignore else ""
    print(f"allowed: {int(free)} GiB free, host hour {hour}, {len(up)} up{unused}")
    return 0


def main(argv: list) -> int:
    floors = {"start": START_GIB, "go-on": GO_ON_GIB, "second": SECOND_GIB}
    if len(argv) == 2 and argv[1] in floors:
        print(floors[argv[1]])
        return 0
    if len(argv) == 3 and argv[1] == "window" and argv[2].isdigit() and int(argv[2]) < 24:
        return 0 if in_window(int(argv[2])) else 1
    if len(argv) > 1 and argv[1] == "check":
        parser = argparse.ArgumentParser(prog="guest_floors.py check")
        parser.add_argument("--allow-second", action="store_true")
        parser.add_argument("--lanes-yield", action="store_true")
        parser.add_argument("--ignore", metavar="REASON")
        parser.add_argument("--tart")
        parser.add_argument("--state", metavar="FREE_GIB,HOUR", help="for tests, in place of this machine's own")
        args = parser.parse_args(argv[2:])
        try:
            return check(args)
        except (OSError, ValueError, IndexError, subprocess.SubprocessError) as error:
            print(f"guest_floors.py: could not tell: {error}", file=sys.stderr)
            return 2
    print("usage: guest_floors.py start|go-on|second | window HOUR | check [--allow-second] [--lanes-yield] [--ignore REASON]",
          file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
