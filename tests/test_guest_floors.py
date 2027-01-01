#!/usr/bin/env python3
"""scripts/guest_floors.py: when a guest may start, by free space and by the host's hour.

No host and no VM: free space and hour are given, and tart is a stand-in that only lists.
"""
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
sys.path.insert(0, str(SCRIPTS))
import guest_floors as floors  # noqa: E402


class Rules(unittest.TestCase):
    def test_the_window_is_two_up_to_six(self):
        self.assertEqual([h for h in range(24) if floors.in_window(h)], [2, 3, 4, 5])
        self.assertIsNone(floors.refusal(200, 1))
        self.assertIsNone(floors.refusal(200, 6))
        self.assertIn("no guest starts from 2 to 6 AM", floors.refusal(200, 2))

    def test_the_floors(self):
        self.assertIsNone(floors.refusal(50, 12))
        self.assertEqual(floors.refusal(49.9, 12), "49 GiB free, 50 needed to start a guest")
        self.assertIsNone(floors.refusal(60, 12, second=True))
        self.assertEqual(floors.refusal(59.9, 12, second=True), "59 GiB free, 60 needed for a second guest")

    def test_both_rules_are_named_when_both_stop_it(self):
        why = floors.refusal(41, 3)
        self.assertIn("past 3 AM", why)
        self.assertIn("41 GiB free", why)

    def test_the_hour_is_the_machines_own_whatever_tz_says(self):
        seen = set()
        saved = os.environ.get("TZ")
        try:
            for zone in ("UTC0", "XXX-11"):
                os.environ["TZ"] = zone
                seen.add(floors.host_hour())
        finally:
            os.environ.pop("TZ") if saved is None else os.environ.update(TZ=saved)
        self.assertEqual(len(seen), 1)


class Cli(unittest.TestCase):
    def run_cli(self, *args):
        done = subprocess.run([sys.executable, str(SCRIPTS / "guest_floors.py"), *args], capture_output=True, text=True)
        return done.returncode, done.stdout.strip()

    def check(self, state, *args, up=()):
        with tempfile.TemporaryDirectory() as temp:
            tart = Path(temp) / "tart"
            rows = ["Source Name Disk Size Accessed State", "local c11-sandbox-golden 50 32 now stopped", *(f"local {vm} 50 32 now running" for vm in up)]
            tart.write_text("#!/bin/sh\ncat <<'X'\n" + "\n".join(rows) + "\nX\n")
            tart.chmod(0o755)
            return self.run_cli("check", "--tart", str(tart), "--state", state, *args)

    def test_it_answers_for_an_hour(self):
        self.assertEqual([self.run_cli("window", h)[0] for h in ("1", "2", "5", "6", "24", "x")], [1, 0, 0, 1, 2, 2])

    def test_a_start(self):
        self.assertEqual(self.check("50,12")[0], 0)
        for state, rule in (("49,12", "49 GiB free, 50 needed"), ("200,2", "past 2 AM"), ("200,5", "past 5 AM")):
            code, said = self.check(state)
            self.assertEqual((code, said.count("\n")), (1, 0))
            self.assertIn(rule, said)
            self.assertIn('--ignore-floors "<reason>"', said)

    def test_beside_another_guest(self):
        up = ["c11-sb-a"]
        self.assertIn("--allow-second", self.check("200,12", up=up)[1])
        self.assertEqual(self.check("59,12", "--allow-second", up=up)[0], 1)
        self.assertEqual(self.check("60,12", "--allow-second", up=up)[0], 0)
        self.assertEqual(self.check("200,12", "--allow-second", "--ignore", "why", up=["c11-sb-a", "c11-sb-b"])[0], 1)
        self.assertEqual(self.check("50,12", "--lanes-yield", up=["c11-ht-lane"])[0], 0)
        self.assertEqual(self.check("50,12", up=["c11-ht-lane"])[0], 1)

    def test_the_override_says_what_it_went_past(self):
        code, said = self.check("41,3", "--ignore", "the cut can not wait")
        self.assertEqual(code, 0)
        for part in ("the cut can not wait", "past 3 AM", "41 GiB free"):
            self.assertIn(part, said)
        self.assertEqual(self.check("41,3", "--ignore", " ")[0], 2)

    def test_no_answer_is_never_a_yes(self):
        self.assertEqual(self.check("nonsense")[0], 2)
        self.assertEqual(self.run_cli("check", "--tart", "/no/such/tart")[0], 2)

    def test_given_numbers_never_stand_in_beside_the_real_tart(self):
        with tempfile.TemporaryDirectory() as temp:
            tart = Path(temp) / "tart"
            tart.write_text("#!/bin/sh\n")
            tart.chmod(0o755)
            for args in (["--tart", str(tart)], []):
                done = subprocess.run([sys.executable, str(SCRIPTS / "guest_floors.py"), "check", "--state", "500,12", *args],
                                      env={**os.environ, "PATH": temp + ":" + os.environ["PATH"]}, capture_output=True, text=True)
                self.assertEqual(done.returncode, 2, done.stdout)
                self.assertIn("only for a stand-in tart", done.stderr)


if __name__ == "__main__":
    unittest.main()
