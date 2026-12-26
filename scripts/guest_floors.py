#!/usr/bin/env python3
"""The free space a sandbox guest needs on the Tart host, for every lane that boots one.

A clone grows while it runs and shares its disk with every other guest, so starting one takes more
room than going on with one that is already up, and a second guest beside a running one takes more
still. Only an owner's release check starts a second guest; the lanes run one at a time and use only
the start and go-on floors. Shell callers: guest_floors.py start|go-on|second.
"""
import sys

START_GIB = 50  # free space needed to start a guest
GO_ON_GIB = 40  # free space needed to go on with a guest that is up
SECOND_GIB = 60  # free space needed to start a second guest while the first runs


def main(argv: list) -> int:
    floors = {"start": START_GIB, "go-on": GO_ON_GIB, "second": SECOND_GIB}
    if len(argv) != 2 or argv[1] not in floors:
        print("usage: guest_floors.py start|go-on|second", file=sys.stderr)
        return 2
    print(floors[argv[1]])
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
