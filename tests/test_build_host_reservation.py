#!/usr/bin/env python3
"""The shared build host's reservation, through the real scripts and a stand-in tool.

Admission (scripts/atlas_build_slots.py): a build waits while another project holds the host or cores are
short, goes when that ends, and goes at once when the tool is missing, broken or silent.
The release hold (scripts/release_hold.py): one step of a cut holds the host, renews, and lets go however
it ends. No build host, no network; tests/fixtures/reserve_tool.py answers for the tool. Under 30 s.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import socket_guard

socket_guard.install()
import json
from pathlib import Path
import re
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SLOTS = ROOT / "scripts/atlas_build_slots.py"
HOLD = ROOT / "scripts/release_hold.py"
STUB = ROOT / "tests/fixtures/reserve_tool.py"


class Base(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name)
        self.stub = self.base / "stub"
        self.stub.mkdir()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("C11_")}
        self.env.update(HOME=str(self.base), PYTHONDONTWRITEBYTECODE="1", RESERVE_STUB=str(self.stub), C11_BUILD_HOST_RESERVE=str(STUB),
                        C11_ATLAS_SLOTS_DIR=str(self.base / "slots"), C11_ATLAS_SLOT_POLL_SECONDS="0.02",
                        C11_ATLAS_ADMISSION_LOG=str(self.base / "admission.jsonl"),
                        C11_RESERVE_EVENTS=str(self.base / "events.jsonl"), C11_BUILD_LOCK_TIMEOUT="15",
                        C11_RESERVE_POLL_SECONDS="0.1", C11_RELEASE_WATCH_S="0.1", C11_RELEASE_CORES_WAIT_S="0",
                        C11_RELEASE_RETRY_S="0.1")

    def hold(self, project, seconds=600):
        (self.stub / "hold.json").write_text(json.dumps({"project": project, "until": time.time() + seconds, "why": "by hand"}))

    def holder(self):
        try:
            return json.loads((self.stub / "hold.json").read_text())["project"]
        except OSError:
            return None

    def free(self, cores):
        temporary = self.stub / "free.new"
        temporary.write_text(str(cores))
        temporary.replace(self.stub / "free")

    def calls(self, command=None):
        try:
            rows = [json.loads(line) for line in (self.stub / "calls").read_text().splitlines()]
        except OSError:
            return []
        return [row for row in rows if command is None or row[0] == command]

    def until(self, check, what, limit=8):
        deadline = time.monotonic() + limit
        while not check():
            self.assertLess(time.monotonic(), deadline, f"never happened: {what}")
            time.sleep(0.02)


class Admission(Base):
    def build(self, slug="some-seat", **env):
        process = subprocess.Popen([sys.executable, str(SLOTS), slug, "/bin/echo", "BUILT"], env={**self.env, **env},
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.addCleanup(lambda: process.poll() is None and process.kill())
        return process

    def done(self, process, code=0):
        out, _ = process.communicate(timeout=15)
        self.assertEqual(process.returncode, code, out)
        self.assertEqual("BUILT" in out, code == 0, out)
        return out

    def waits(self):
        path = self.base / "events.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def test_another_projects_hold_is_waited_out_and_the_wait_is_one_line(self):
        self.hold("neighbour")
        build = self.build()
        self.until(lambda: len(self.calls("status")) >= 3, "the build looks again")
        self.assertIsNone(build.poll(), "it started under another project's hold")
        # It holds no lane while it waits: another project's release must not also block c11's own work.
        other = self.done(self.build("another-seat", C11_BUILD_HOST_RESERVE="/nonexistent"))
        self.assertIn("slot=3", other)
        (self.stub / "hold.json").unlink()
        out = self.done(build)
        self.assertIn("waiting for the build host: neighbour holds it until", out)
        row, = self.waits()
        self.assertEqual((row["event"], row["job"], row["need"], row["holder"], row["reason"], row["outcome"]),
                         ("reserve-wait", "seat-build", 8, "neighbour", "held", "go"))
        self.assertEqual(row["free_cores"], 24)
        self.assertGreater(row["seconds_waited"], 0)
        self.assertIn("[atlas-slots] reserve-wait {", out)
        admitted = json.loads((self.base / "admission.jsonl").read_text().splitlines()[-1])
        self.assertEqual(admitted["reserve_wait"]["holder"], "neighbour")
        # Refused once, then a go before and after it takes a lane; every look between reads `status`.
        self.assertEqual(len(self.calls("gate")), 3, "a waiting build filled the shared log with refused gates")

    def test_a_gap_between_two_steps_of_a_release_is_not_a_go(self):
        self.hold("neighbour")
        build = self.build(C11_RESERVE_POLL_SECONDS="1")
        self.until(lambda: len(self.calls("status")) >= 1, "the build waits")
        (self.stub / "hold.json").unlink()
        seen = len(self.calls("status"))
        self.until(lambda: len(self.calls("status")) > seen, "one clear look")
        time.sleep(0.5)  # half way to its next look
        self.hold("neighbour")
        self.until(lambda: len(self.calls("status")) > seen + 2, "two more looks")
        self.assertIsNone(build.poll(), "it took the gap between two steps")
        (self.stub / "hold.json").unlink()
        self.done(build)

    def test_c11s_own_hold_lets_its_builds_through(self):
        self.hold("c11")
        self.assertIn("reservation job=seat-build need=8: go:", self.done(self.build()))
        self.assertEqual(self.waits(), [])
        self.assertEqual(self.calls("gate")[0], ["gate", "--project", "c11", "--need", "8"])

    def test_short_of_cores_waits_until_they_are_free(self):
        self.free(3)
        build = self.build()
        self.until(lambda: len(self.calls("status")) >= 3, "the build looks again")
        self.assertIsNone(build.poll(), "it started short of cores")
        self.free(9)
        self.assertIn("3.0 free cores, needs 8", self.done(build))
        self.assertEqual([(w["reason"], w["outcome"], w["holder"]) for w in self.waits()], [("cores", "go", None)])

    def test_a_job_that_may_not_go_short_defers_at_its_own_limit(self):
        self.free(3)
        out = self.done(self.build("astra-466", C11_BUILD_LOCK_TIMEOUT="0.6"), code=75)
        self.assertIn("[atlas-slots] admission timed out waiting for the build host: 3.0 free cores, needs 4", out)
        self.assertEqual([(w["job"], w["outcome"]) for w in self.waits()], [("main-backstop", "gave-up")])

    def test_the_tool_finds_the_systems_own_commands_under_a_lanes_short_path(self):
        # It runs iostat and lsof by name; without iostat it can't count the cores and answers go.
        self.done(self.build(PATH="/opt/homebrew/bin:/usr/bin:/bin"))
        self.assertIn("/usr/sbin", (self.stub / "path").read_text().split(":"))

    def test_a_missing_broken_or_silent_tool_leaves_the_gate_open(self):
        for name, why, env in (("missing", "no reservation tool on this machine", {"C11_BUILD_HOST_RESERVE": "/nonexistent"}),
                               ("broken", "the reservation tool exited 1", {}),
                               ("hang", "gave no answer in 1 s", {"C11_RESERVE_CALL_SECONDS": "1"})):
            with self.subTest(name):
                (self.stub / name).touch()
                started = time.monotonic()
                out = self.done(self.build(**env))
                (self.stub / name).unlink()
                self.assertEqual(out.count("reservation gate skipped: "), 1, out)
                self.assertIn(why, out)
                self.assertLess(time.monotonic() - started, 6)

    def test_a_tool_that_goes_silent_during_a_wait_lets_the_build_go(self):
        self.hold("neighbour")
        build = self.build(C11_RESERVE_CALL_SECONDS="1")
        self.until(lambda: len(self.calls("status")) >= 2, "the build waits")
        (self.stub / "hang").touch()
        self.done(build)
        self.assertEqual([w["outcome"] for w in self.waits()], ["skipped"])


@unittest.skipUnless(sys.platform == "darwin", "the guests' scripts run on a Mac")
class Guest(Base):
    """scripts/sandbox-up.sh asks before it uploads or clones. The stand-in tart only lists the goldens, and
    the sandbox has no guest key, so a run that got its turn stops at the next check."""

    PAST_IT = "Golden-image setup installs this key"

    def up(self, **env):
        tart = self.base / "tart"
        tart.write_text(f"""#!/bin/sh
[ "$1" = list ] || {{ echo "$@" >> {self.base}/tart-calls; exit 1; }}
echo 'local c11-sandbox-golden 50 32 now stopped'
echo 'local c11-sandbox-golden-b 50 32 now stopped'
""")
        tart.chmod(0o755)
        process = subprocess.Popen(["/bin/bash", str(ROOT / "scripts/sandbox-up.sh"), "resv-test", "--no-app"],
                                   env={**self.env, "C11_SANDBOX_HOST": "local", "C11_SANDBOX_TART_BIN": str(tart), "C11_SANDBOX_TEST_STATE": "200,12", **env},
                                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.addCleanup(lambda: process.poll() is None and process.kill())
        return process

    def test_a_guest_waits_out_a_hold_and_is_refused_when_cores_are_short(self):
        self.hold("neighbour")
        waiting = self.up()
        self.until(lambda: len(self.calls("status")) >= 3, "it looks again")
        self.assertIsNone(waiting.poll())
        (self.stub / "hold.json").unlink()
        out, _ = waiting.communicate(timeout=15)
        self.assertIn('"job": "sandbox-guest"', out)
        self.assertIn(self.PAST_IT, out)
        self.free(2.5)
        refused = self.up()
        out, _ = refused.communicate(timeout=15)
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("refused: 2.5 free cores, needs 4", out)
        self.assertNotIn(self.PAST_IT, out)
        out, _ = self.up(C11_RESERVE_NEED="0").communicate(timeout=15)  # a release check has asked already
        self.assertIn(self.PAST_IT, out)
        self.assertFalse((self.base / "tart-calls").exists(), "a guest was cloned")


class Patience(Base):
    """The clock-bound rule, in process: after its patience a job goes short, but never through a hold."""

    def test_goes_short_of_cores_once_and_still_respects_a_hold(self):
        import importlib.util
        import unittest.mock
        spec = importlib.util.spec_from_file_location("slots", SLOTS)
        slots = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(slots)
        rows = []
        with unittest.mock.patch.dict(os.environ, self.env):
            self.free(2)
            turn = slots.Reservation("pr-gate", 8, core_wait=0.3, report=rows.append)
            self.assertIn("2.0 free cores", turn.look())
            self.until(lambda: turn.look() is None, "it goes short")
            self.assertEqual([r["outcome"] for r in rows], ["short"])
            self.assertIsNone(turn.look(), "it waited for cores a second time")
            self.hold("neighbour")
            self.assertIn("neighbour holds it", turn.look())


class ReleaseHold(Base):
    def setUp(self):
        super().setUp()
        self.state = self.base / "cut" / "release-hold.json"
        self.registry = self.base / ".local/state/c11/release-hold.json"
        self.addCleanup(self.keepers_end)

    def keepers_end(self):
        """No keeper outlives its test: each ends once its state file is gone."""
        for log in self.base.rglob("release-hold.log"):
            log.with_suffix(".json").unlink(missing_ok=True)
        for log in self.base.rglob("release-hold.log"):
            for pid in re.findall(r"keeper (\d+):", log.read_text()):
                self.until(lambda: subprocess.run(["ps", "-p", pid], stdout=subprocess.DEVNULL).returncode, "the keeper ends", 15)

    def tool(self, mode, *args, state=None, **env):
        return subprocess.run([sys.executable, str(HOLD), mode, "--state", str(state or self.state), *args],
                              env={**self.env, **env}, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=25)

    def start(self, *args, state=None, parent=None, need="8", **env):
        return self.tool("start", "--why", "9.8.7 cut", "--need", need, "--parent", str(parent or os.getpid()), *args,
                         state=state, **env)

    def cut(self, body, **env):
        """A shell cut that holds the host the way release-local.sh does, in its own session."""
        script = (f'trap \'"$PY" "$HOLD" stop --state "$STATE"\' EXIT\n'
                  f'"$PY" "$HOLD" start --state "$STATE" --why "9.8.7 cut" --need 8 --parent $$ || exit 1\n{body}\n')
        # A test run in the background inherits an ignored Ctrl-C; a cut in a terminal does not.
        process = subprocess.Popen(["/bin/bash", "-c", script], start_new_session=True, stdout=subprocess.DEVNULL,
                                   preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
                                   env={**self.env, "PY": sys.executable, "HOLD": str(HOLD), "STATE": str(self.state), **env})
        self.addCleanup(lambda: process.poll() is None and process.kill())
        return process

    def test_a_cut_holds_the_host_and_lets_go(self):
        self.assertEqual(self.start("--seat", "some-seat").returncode, 0)
        self.assertEqual(self.holder(), "c11")
        mark = "9.8.7 cut (step " + json.loads(self.state.read_text())["id"][:8] + ")"
        self.assertEqual(self.calls("hold"), [["hold", "--project", "c11", "--why", mark, "--seat", "some-seat",
                                              "--minutes", "20"]])
        self.assertEqual(self.tool("stop").returncode, 0)
        self.assertIsNone(self.holder())
        self.assertFalse(self.state.exists())

    def test_a_cut_that_fails_or_is_interrupted_or_killed_lets_go(self):
        for name, sent in (("fails", None), ("ctrl-c", signal.SIGINT), ("terminated", signal.SIGTERM), ("killed", signal.SIGKILL)):
            with self.subTest(name):
                building = self.base / f"building-{name}"
                process = self.cut(f"touch {building}; " + ("sleep 20" if sent else "exit 3"))
                self.until(building.exists, "the cut builds")
                if sent:
                    self.assertEqual(self.holder(), "c11")
                    # Ctrl-C reaches the whole foreground group; kill -9 only the script, with no trap to run.
                    (os.kill if sent == signal.SIGKILL else os.killpg)(process.pid, sent)
                process.wait(timeout=15)
                self.until(lambda: self.holder() is None, "the hold is let go")
                self.until(lambda: not self.state.exists(), "the keeper ends")

    def test_the_hold_is_renewed_while_the_cut_runs(self):
        self.start(C11_RELEASE_RENEW_S="0.2")
        self.until(lambda: len(self.calls("hold")) >= 3, "two renewals")
        self.tool("stop")
        time.sleep(0.6)
        self.assertIsNone(self.holder(), "a renewal took the hold back after it was let go")

    def test_the_last_step_of_a_cut_lets_go_and_only_the_first_asks_for_cores(self):
        second = self.base / "check" / "release-hold.json"
        self.assertEqual(self.start().returncode, 0)
        self.free(1)  # the first step is using them
        self.assertEqual(self.start(state=second).returncode, 0)
        self.assertIn("c11 still holds the build host for: 9.8.7 cut", self.tool("stop").stdout)
        self.assertEqual(self.holder(), "c11")
        self.tool("stop", state=second)
        self.assertIsNone(self.holder())

    def ends_in(self):
        return json.loads((self.stub / "hold.json").read_text())["until"] - time.time()

    def test_a_hold_taken_by_hand_ends_when_its_owner_said(self):
        for name, minutes in (("longer than a step's", 60), ("shorter than a step's", 5)):
            with self.subTest(name):
                self.hold("c11", seconds=minutes * 60)
                self.assertEqual(self.start().returncode, 0)
                self.assertGreater(self.ends_in(), max(minutes, 20) * 60 - 30)
                self.assertIn("still holds the build host for: by hand", self.tool("stop").stdout)
                self.assertAlmostEqual(self.ends_in(), minutes * 60, delta=65)
                (self.stub / "hold.json").unlink()
                self.registry.unlink()

    def test_a_hold_taken_by_hand_during_a_cut_stays_whatever_its_length(self):
        for minutes in (60, 20, 15):
            with self.subTest(minutes=minutes):
                self.start()
                self.hold("c11", seconds=minutes * 60)
                self.tool("stop")
                self.assertAlmostEqual(self.ends_in(), minutes * 60, delta=10)
                (self.stub / "hold.json").unlink()

    def test_a_hold_by_hand_that_its_owner_let_go_never_comes_back(self):
        for name, minutes in (("longer than a step's", 110), ("covered by a step's", 5)):
            with self.subTest(name, when="during the cut"):
                self.hold("c11", seconds=minutes * 60)
                self.start()
                (self.stub / "hold.json").unlink()
                self.tool("stop")
                self.assertIsNone(self.holder())
            with self.subTest(name, when="before the next cut"):
                self.hold("c11", seconds=minutes * 60)
                self.start()
                self.tool("stop")
                self.assertEqual(self.holder(), "c11")
                (self.stub / "hold.json").unlink()
                self.start()
                self.tool("stop")
                self.assertIsNone(self.holder())

    def test_two_steps_that_both_end_leave_nothing_however_slow_the_tool(self):
        second = self.base / "check" / "release-hold.json"
        self.start()
        data = json.loads(self.registry.read_text())
        next(iter(data["steps"].values()))["until"] = time.time() + 601  # rounds up to 11 minutes
        self.registry.write_text(json.dumps(data))
        self.start(state=second)
        self.tool("stop", state=second)
        late = json.loads((self.stub / "hold.json").read_text())
        late["until"] += 30  # the tool stamped it late
        (self.stub / "hold.json").write_text(json.dumps(late))
        self.tool("stop")
        self.assertIsNone(self.holder())

    def test_a_hold_taken_by_a_tool_that_then_went_silent_is_let_go(self):
        (self.stub / "silent-hold").touch()
        run = self.start(C11_RELEASE_TOOL_S="1")
        self.assertEqual(run.returncode, 0, run.stdout)
        self.assertIn("reservation skipped, going ahead", run.stdout)
        self.assertEqual(self.holder(), "c11")
        (self.stub / "silent-hold").unlink()
        self.tool("stop")
        self.assertIsNone(self.holder())

    def test_short_of_cores_with_a_release_that_fails_still_ends_the_hold(self):
        self.free(2)
        (self.stub / "stuck-release").touch()
        self.assertEqual(self.start(C11_RELEASE_RENEW_S="0.5").returncode, 75)
        self.assertEqual(self.holder(), "c11")
        (self.stub / "stuck-release").unlink()
        self.until(lambda: self.holder() is None, "the keeper lets go", limit=20)

    def test_a_hold_by_hand_survives_a_tool_that_half_answers(self):
        with self.subTest("status gives no answer"):
            self.hold("c11", seconds=6600)
            (self.stub / "no-status").touch()
            self.start()
            (self.stub / "no-status").unlink()
            self.tool("stop")
            self.assertAlmostEqual(self.ends_in(), 6600, delta=65)
        with self.subTest("the hold that covers it is taken without an answer"):
            self.hold("c11", seconds=600)
            (self.stub / "silent-hold").touch()
            self.start(C11_RELEASE_TOOL_S="1")
            (self.stub / "silent-hold").unlink()
            stopped = self.tool("stop").stdout
            self.assertAlmostEqual(self.ends_in(), 600, delta=65)
            self.assertNotIn("another project held", stopped)

    def test_a_step_knows_its_hold_by_the_mark_alone(self):
        (self.stub / "silent-hold").touch()
        step = [sys.executable, str(HOLD), "host"], ["--id", "ab" * 16, "--tool", str(STUB)]
        taken = subprocess.run([*step[0], "take", *step[1]], env={**self.env, "C11_RELEASE_TOOL_S": "1"},
                               stdout=subprocess.PIPE, text=True, timeout=20)
        self.assertIn('"unreachable"', taken.stdout)
        self.assertEqual((self.holder(), json.loads(self.registry.read_text())["steps"]), ("c11", {}))
        subprocess.run([*step[0], "drop", *step[1]], env=self.env, stdout=subprocess.DEVNULL, timeout=20)
        self.assertIsNone(self.holder())

    def test_tool_trouble_is_not_called_another_projects_hold(self):
        self.start(C11_RELEASE_RENEW_S="0.1")
        (self.stub / "broken").touch()
        log = self.state.with_suffix(".log")
        self.until(lambda: "renew: unreachable" in log.read_text(), "a renewal that fails")
        (self.stub / "broken").unlink()
        self.assertNotIn("another project", self.tool("stop").stdout)

    def test_the_keeper_finishes_a_stop_that_could_not(self):
        self.start(C11_RELEASE_RENEW_S="1")
        (self.stub / "stuck-release").touch()
        self.assertIn("could not let go", self.tool("stop").stdout)
        self.assertEqual(self.holder(), "c11")
        (self.stub / "stuck-release").unlink()
        self.until(lambda: self.holder() is None, "the keeper lets go", limit=20)
        self.until(lambda: not self.state.exists(), "the keeper ends")

    def test_what_a_dead_step_left_does_not_outlive_it(self):
        self.start()  # and suppose this script and its keeper are both killed
        data = json.loads(self.registry.read_text())
        next(iter(data["steps"].values()))["until"] = time.time() + 120
        self.registry.write_text(json.dumps(data))
        second = self.base / "check" / "release-hold.json"
        self.start(state=second)
        self.tool("stop", state=second)
        self.assertLess(self.ends_in(), 200)

    def test_a_hold_that_ran_out_is_taken_again(self):
        self.start(C11_RELEASE_RENEW_S="0.2")
        self.until(lambda: len(self.calls("hold")) >= 2, "a renewal")
        (self.stub / "hold.json").unlink()  # the machine slept past the lease
        self.registry.write_text("{}")
        self.until(lambda: self.holder() == "c11", "the hold is back")
        self.tool("stop")
        self.assertIsNone(self.holder())

    def test_a_failed_release_is_tried_again_and_stays_ours(self):
        self.start()
        (self.stub / "broken").touch()
        self.assertIn("could not let go", self.tool("stop").stdout)
        self.assertTrue(self.state.exists(), "nothing is left to try again")
        (self.stub / "broken").unlink()
        self.tool("stop")
        self.assertIsNone(self.holder())

    def test_short_of_cores_stops_with_the_question_and_no_hold(self):
        self.free(2)
        run = self.start()
        self.assertEqual(run.returncode, 75, run.stdout)
        self.assertIn('Needs you:\n1. The release step "9.8.7 cut" has not started', run.stdout)
        self.assertIn("c11 is waiting for 8 free cores and has 2.0. Bump them?", run.stdout)
        self.assertIsNone(self.holder())
        self.assertEqual(self.calls("bump"), [])
        self.assertEqual(self.start(C11_RELEASE_NEED_CORES="0").returncode, 0)
        self.tool("stop")

    def test_another_projects_hold_stops_the_cut_and_stays(self):
        self.hold("neighbour")
        for name in ("a working tool", "no-status"):
            with self.subTest(name):
                (self.stub / name).touch()
                run = self.start()
                self.assertEqual(run.returncode, 75, run.stdout)
                self.assertIn("Needs you:\n1. ", run.stdout)
                self.tool("stop")
                self.assertEqual(self.holder(), "neighbour")
                self.assertEqual(self.calls("release"), [])

    def test_no_tool_or_no_host_goes_ahead_and_says_so(self):
        for name, args, env in (("missing", (), {"C11_BUILD_HOST_RESERVE": "/nonexistent"}),
                                ("no host", ("--host", "nowhere.invalid"), {})):
            with self.subTest(name):
                run = self.start(*args, **env)
                self.assertEqual(run.returncode, 0, run.stdout)
                self.assertEqual(run.stdout.count("reservation skipped, going ahead"), 1, run.stdout)
                if name == "missing":
                    self.assertNotIn("could not", self.tool("stop", **env).stdout)
                    self.assertFalse(self.state.exists())

    def test_a_start_or_a_renewal_that_arrives_after_the_stop_does_not_hold(self):
        self.start()
        step = json.loads(self.state.read_text())["id"]
        self.tool("stop")
        for op in ("take", "renew"):
            late = subprocess.run([sys.executable, str(HOLD), "host", op, "--id", step, "--tool", str(STUB)],
                                  env=self.env, stdout=subprocess.PIPE, text=True, timeout=20)
            self.assertIn("let go already", late.stdout)
            self.assertIsNone(self.holder())


if __name__ == "__main__":
    unittest.main()
