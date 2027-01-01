#!/usr/bin/env python3
"""scripts/release-check.py: which legs a diff asks for, and when a guest may start.

No guest, no host and no network: the selector gets lists of paths, and admission gets a stand-in host.
"""
import importlib.util
import threading
import time
import unittest
from pathlib import Path
from types import SimpleNamespace

REPO = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("release_check", REPO / "scripts" / "release-check.py")
rc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rc)
rc.say = lambda text: None

# Part of what changed from v2.0.7 to v2.0.8: a journal fix among agent, browser and docs work.
V2_0_8 = ["CHANGELOG.md", "CLI/CMUXCLI+Mailbox.swift", "GhosttyTabs.xcodeproj/project.pbxproj", "Resources/bin/dsh",
          "Sources/HC/HCLaunchPolicy.swift", "Sources/Journal/JournalReducer.swift", "Sources/SessionPersistence.swift",
          "Sources/Panels/OperatorOnlyBrowser.swift", "docs/security-threat-model.md", "vendor/bonsplit"]


class Select(unittest.TestCase):
    def setUp(self):
        self.rows = rc.read_paths(rc.PATHS_FILE.read_text())

    def test_a_journal_change_asks_for_the_full_matrix_and_says_why(self):
        legs, why = rc.choose(V2_0_8, self.rows)
        self.assertEqual(set(legs), set(rc.ALWAYS + rc.FULL))
        self.assertEqual(why, {"journal": ["Sources/Journal/JournalReducer.swift"], "store": ["Sources/SessionPersistence.swift"]})

    def test_docs_and_other_app_code_ask_for_the_minimum(self):
        for changed in (["docs/c11-ci.md", "CHANGELOG.md"], ["Sources/Panels/OperatorOnlyBrowser.swift"], []):
            self.assertEqual(rc.choose(changed, self.rows), (["own", "update"], {}))

    def test_each_area_alone_asks_for_the_full_matrix(self):
        for path, area in (("Sources/Migration/C11Migration.swift", "migration"), ("Sources/c11App.swift", "startup"),
                           ("Sources/WorkspaceSnapshotStore.swift", "store"), ("Resources/hc/hc-source.json", "startup")):
            legs, why = rc.choose([path], self.rows)
            self.assertEqual((set(legs), why), (set(rc.ALWAYS + rc.FULL), {area: [path]}))

    def test_every_listed_path_exists(self):
        # A renamed file would drop off the list without a sound, and its release would get the minimum.
        self.assertEqual([p for p, _ in self.rows if not (REPO / p).exists()], [])

    def test_a_malformed_list_is_refused(self):
        with self.assertRaises(rc.Failed):
            rc.read_paths("Sources/Journal/\n")

    def test_previous_releases_are_ordered_by_number(self):
        rc.git, real = (lambda *a: "v2.0.9 v2.0.10 v1.8.1 v2.0.11 nightly v2.0.10-rc1"), rc.git
        try:
            self.assertEqual(rc.releases_before("v2.0.11"), ["v2.0.10", "v2.0.9", "v1.8.1"])
        finally:
            rc.git = real


class StandInHost:
    def __init__(self, free, others=(), hour=12):
        self.free, self.up, self.hour = free, list(others), hour

    def state(self):
        return list(self.up), self.free, self.hour


class Admission(unittest.TestCase):
    def refusal(self, free, others=(), mine=(), most=2, crossed=False):
        guests = rc.Guests(None, most)
        guests.active, guests.crossed = {m: 0 for m in mine}, crossed
        return guests.refusal([*others, *("c11-sb-" + m for m in mine)], free)

    def test_the_first_guest_needs_an_empty_host_and_the_start_floor(self):
        self.assertIsNone(self.refusal(50))
        self.assertIn("50 needed to start", self.refusal(49))
        self.assertIn("another guest is up: c11-ht-lane", self.refusal(200, others=["c11-ht-lane"]))

    def test_the_second_needs_its_own_floor_and_no_other_owner(self):
        self.assertIsNone(self.refusal(60, mine=["a"]))
        self.assertIn("60 needed for a second", self.refusal(59, mine=["a"]))
        self.assertIn("another guest is up", self.refusal(200, others=["c11-sb-owner"], mine=["a"]))
        self.assertIsNotNone(self.refusal(200, mine=["a"], most=1))
        self.assertIsNotNone(self.refusal(200, mine=["a", "b"]))

    def test_crossing_the_go_on_floor_leaves_one_guest_at_a_time(self):
        guests = rc.Guests(None, 2)
        guests.active = {"a": 0}
        guests.note(40)
        self.assertFalse(guests.crossed)
        guests.note(39)
        self.assertTrue(guests.crossed)
        self.assertIn("one guest at a time", guests.refusal(["c11-sb-a"], 200))
        guests.active = {}
        self.assertIsNone(guests.refusal([], 50))

    def test_guests_start_in_the_queue_order_and_the_second_waits_for_the_first_to_be_up(self):
        host, order = StandInHost(100), []
        guests = rc.Guests(host, 2)
        guests.queue = ["a", "b", "c"]

        def up(name):
            def boot(second):
                order.append((name, second, list(host.up)))
                time.sleep(0.05)
                host.up.append("c11-sb-" + name)
            return boot
        threads = [threading.Thread(target=guests.start, args=(n, up(n)), daemon=True) for n in ("c", "b", "a")]
        for t in threads:
            t.start()
        threads[1].join(10)
        threads[2].join(10)
        self.assertEqual(order, [("a", False, []), ("b", True, ["c11-sb-a"])])
        host.up.remove("c11-sb-a")
        guests.active.pop("a")
        threads[0].join(10)
        self.assertEqual(order[2], ("c", True, ["c11-sb-b"]))
        self.assertEqual(guests.queue, [])

    def test_the_nightly_window_stops_the_check_and_an_override_goes_past_it_and_the_floors(self):
        for hour, starts in ((1, True), (2, False), (5, False), (6, True)):
            guests, booted = rc.Guests(StandInHost(100, hour=hour), 1), []
            if starts:
                guests.start("a", booted.append)
            else:
                with self.assertRaisesRegex(rc.Failed, "no guest starts from 2 to 6 AM"):
                    guests.start("a", booted.append)
            self.assertEqual(booted, [False] if starts else [], hour)
        guests, booted = rc.Guests(StandInHost(41, hour=3), 1, ignore="the release can not wait"), []
        guests.start("a", booted.append)
        self.assertEqual(booted, [False])

    def test_the_override_reaches_sandbox_up(self):
        for ignore in (None, "the release can not wait"):
            ran = []
            leg = rc.Leg.__new__(rc.Leg)
            leg.run_id, leg.steps = "a", []
            leg.script = lambda *argv, **_: ran.append(argv)
            leg.check = SimpleNamespace(args=SimpleNamespace(ignore_floors=ignore), guests=rc.Guests(StandInHost(100), 1, ignore))
            leg.boot("--no-app")
            self.assertEqual(ran, [("scripts/sandbox-up.sh", "a", "--no-app", *(["--ignore-floors", ignore] if ignore else []))])

    def test_a_failed_boot_gives_its_slot_back(self):
        guests = rc.Guests(StandInHost(100), 1)

        def boot(second):
            raise rc.Failed("no clone")
        with self.assertRaises(rc.Failed):
            guests.start("a", boot)
        self.assertEqual(guests.active, {})


if __name__ == "__main__":
    unittest.main()
