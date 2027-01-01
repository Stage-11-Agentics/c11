#!/usr/bin/env python3
"""The dsh lane (scripts/c11-dsh-lane.py) from end to end on stand-ins: tart, ssh, lattice, xcodebuild,
Node and npm are fakes under a throwaway HOME. No VM, build, network, board or dsh.

The stand-in dsh leaves a mark if anything on this machine ever runs it; every test checks for it.
"""
import contextlib
import fcntl
import importlib.util
import io
import json
import os
import pathlib
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "tests"))
from test_sandbox_dsh_live import Base  # noqa: E402  the stand-in Node, npm and dsh


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


sys.dont_write_bytecode = True
lane = load("dsh_lane", HERE / "c11-dsh-lane.py")
checks = load("dsh_checks", HERE / "fixtures" / "dsh-guest-checks.py")

FAKE_TART = r'''#!/usr/bin/env python3
import json, os, sys, time
state = os.environ["FAKE_VMS"]
vms = json.load(open(state))
def save():
    json.dump(vms, open(state + ".new", "w")); os.replace(state + ".new", state)
open(os.environ["FAKE_CALLS"], "a").write("tart " + " ".join(sys.argv[1:]) + "\n")
verb, last = sys.argv[1], sys.argv[-1]
if verb == "list":
    print("Source Name Disk Size Accessed State")
    for name, st in vms.items(): print("local", name, 50, 32, "now", st)
elif verb == "clone": vms[last] = "stopped"; save()
elif verb == "run": vms[last] = "running"; save(); time.sleep(60)
elif verb == "stop" and sys.argv[2] in vms: vms[sys.argv[2]] = "stopped"; save()
elif verb == "delete": vms.pop(sys.argv[2], None); save()
elif verb == "ip":
    if os.environ.get("FAKE_NO_IP"): time.sleep(0.3); sys.exit(1)
    print("192.0.2.9")
'''
FAKE_LATTICE = r'''#!/usr/bin/env python3
import json, os, sys
open(os.environ["FAKE_BOARD"], "a").write(json.dumps(sys.argv[1:]) + "\n")
if sys.argv[1] == "list":
    print(json.dumps({"data": json.load(open(os.environ["FAKE_TICKETS"])).get(sys.argv[sys.argv.index("--tag") + 1], [])}))
else: print(json.dumps({"data": {"short_id": "C11-900"}}))
'''
# Copies land in a folder. A guest script is recorded, never run; the one that runs the checks leaves results.
FAKE_SSH = r'''#!/usr/bin/env python3
import os, subprocess, sys, time
command, home = sys.argv[1], os.environ["FAKE_GUEST_HOME"]
if not command.endswith("zsh -s"):
    sys.exit(subprocess.run(["/bin/sh", "-c", command], cwd=home).returncode)
script = sys.stdin.read()
open(os.environ["FAKE_CALLS"], "a").write("guest " + script.replace("\n", "\n  ") + "\n")
if "print -r -- ok" in script: print("ok")
elif "dsh-guest-checks.py" in script:
    if os.environ.get("FAKE_HANG"): open(os.environ["FAKE_HANG"], "w").close(); time.sleep(30)
    open(home + "/c11-dsh-lane/results.jsonl", "w").write(os.environ["FAKE_RESULTS"])
'''
FAKE_SLOT_RUNNER = r'''
import os, pathlib, sys
derived = pathlib.Path(sys.argv[sys.argv.index("-derivedDataPath") + 1])
if os.environ.get("FAKE_BUILD_FAILS"): sys.exit("Sources/X.swift:1:1: error: no")
app = derived / "Build/Products/Debug/c11 DEV.app/Contents"
app.mkdir(parents=True, exist_ok=True)
(app / "Info.plist").write_text("<plist/>")
pathlib.Path(os.environ["C11_ATLAS_SLOT_RECORD_PATH"]).write_text("{}")
'''
TIP, TIP2 = "a" * 40, "b" * 40


def results(*rows, done=True):
    return "".join(json.dumps(r) + "\n" for r in [*rows, *([{"done": True}] if done else [])])


GREEN = results({"check": "send", "proves": "it sends", "ok": True}, {"check": "mail", "proves": "mail", "ok": True, "first_try": "slow"})
RED = results({"check": "send", "proves": "it sends", "ok": True},
              {"check": "resume", "proves": "a killed dsh resumes", "ok": False, "reason": "nothing after 40 s: the resumed session"})


@unittest.skipUnless(sys.platform == "darwin", "macOS tools")
class Lane(Base):
    def setUp(self):
        super().setUp()
        self.root = self.t / "lane"
        (self.root / "board").mkdir(parents=True)
        (self.root / "worktree").symlink_to(HERE.parent)
        self.calls, self.board, self.tickets, self.vms = (self.t / n for n in ("calls", "board.jsonl", "tickets", "vms.json"))
        for path, text in ((self.calls, ""), (self.board, ""), (self.tickets, "{}"), (self.vms, '{"c11-sandbox-golden": "stopped"}')):
            path.write_text(text)
        for name, body in (("tart", FAKE_TART), ("lattice", FAKE_LATTICE), ("ssh", FAKE_SSH), ("slots.py", FAKE_SLOT_RUNNER)):
            (self.t / name).write_text(body)
            (self.t / name).chmod(0o755)
        self.publish("0.9.0-rc.1")
        # /usr/bin/python3 needs a real developer folder behind the one the build names.
        tools = subprocess.run(["/usr/bin/xcode-select", "-p"], capture_output=True, text=True, check=True).stdout.strip()
        (self.t / "Xcode.app/Contents").mkdir(parents=True)
        (self.t / "Xcode.app/Contents/Developer").symlink_to(tools)
        given = dict(self.env, C11_HOST_TESTS_XCODE=self.t / "Xcode.app", C11_HOST_TESTS_TART=self.t / "tart", C11_HOST_TESTS_LATTICE=self.t / "lattice",
                     C11_HOST_TESTS_SLOT_RUNNER=self.t / "slots.py", C11_HOST_TESTS_SANDBOX_ROOT=self.t / "sandbox",
                     FAKE_VMS=self.vms, FAKE_CALLS=self.calls, FAKE_BOARD=self.board, FAKE_TICKETS=self.tickets,
                     FAKE_GUEST_HOME=self.guest / "home", FAKE_RESULTS=GREEN)
        saved = dict(os.environ)
        self.addCleanup(lambda: (os.environ.clear(), os.environ.update(saved)))
        os.environ.update({k: str(v) for k, v in given.items()})
        self.tip, self.free, self.hours, self.changed = TIP, [], [], ["Sources/X.swift"]
        real = lane.load_host_lane
        for name, value in (("load_host_lane", lambda worktree: self.stand_in(real(worktree))), ("GUEST_WAIT_S", 0.2),
                            ("REGISTRY", (self.t / "registry.json").as_uri())):
            self.patch(lane, name, value)
        self.addCleanup(lambda: self.assertFalse(pathlib.Path(self.env["TRIPWIRE"]).exists(), "dsh ran on the host"))
        self.addCleanup(lambda: self.assertFalse((self.home / "dsh-ran.txt").exists(), "dsh's Node ran on the host"))

    def patch(self, target, name, value):
        self.addCleanup(setattr, target, name, getattr(target, name))
        setattr(target, name, value)

    def stand_in(self, ht):
        ht.prepare_worktree = lambda root, ref: (root / "worktree", self.tip)
        ht.changed_paths = lambda *_: self.changed
        ht.link_ghosttykit = lambda _worktree: None
        ht.load_average = lambda: 1.0
        ht.free_gib = lambda _path: self.free.pop(0) if self.free else 200.0
        ht.host_hour = lambda: self.hours.pop(0) if self.hours else 12
        ht.Guest.ssh_argv = lambda _self, command: [str(self.t / "ssh"), command]
        self.ht = ht
        return ht

    def publish(self, version, **about):
        path = self.t / "registry.json"
        have = json.loads(path.read_text()) if path.exists() else {"versions": {}, "time": {}}
        have["versions"][version] = about
        have["time"][version] = f"2026-12-{len(have['versions']):02d}T00:00:00.000Z"
        path.write_text(json.dumps(have))

    def run_lane(self, *flags):
        self.out = io.StringIO()
        with contextlib.redirect_stdout(self.out):
            return lane.main(["c11-dsh-lane.py", "run", "--root", str(self.root), *flags])

    def rows(self):
        return [r for r in self.ht.read_jsonl(self.root / "records/runs.jsonl") if "state" in r]

    def events(self):
        return self.ht.read_jsonl(self.root / "state/events.jsonl")

    def tart(self, verb):
        return [line for line in self.calls.read_text().splitlines() if line.startswith("tart " + verb)]

    def writes(self):
        return [w for w in map(json.loads, self.board.read_text().splitlines()) if w[0] != "list"]

    def assert_no_guest_left(self):
        self.assertEqual(json.loads(self.vms.read_text()), {"c11-sandbox-golden": "stopped"})
        self.assertEqual(self.ht.read_claims(), [])
        self.assertFalse((self.t / "sandbox/clone.lock").exists())
        with (self.t / "sandbox/host-tests.run.lock").open("a+") as lock:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)  # free again

    # ---- the two runs on record

    def test_green(self):
        self.assertEqual(self.run_lane(), 0, self.out.getvalue())
        row = self.rows()[-1]
        self.assertEqual((row["state"], row["dsh"], row["tip"]), ("success", "0.9.0-rc.1", TIP))
        self.assertEqual(row["counts"], {"checks": 2, "failed": 0, "second_try": 1})
        self.assertEqual(self.writes(), [])
        self.assert_no_guest_left()
        self.assertEqual(self.tart("clone"), [f"tart clone c11-sandbox-golden {row['vm']}"])
        self.assertTrue(row["vm"].startswith("c11-ht-dsh-"), "the name sandbox-up may preempt")
        # What the guest got, and what it was told.
        home = self.guest / "home"
        self.assertTrue((home / "c11-dsh-lane/dsh/app/node_modules/@deepseek-ai/dsh/lib/bin.js").exists())
        self.assertTrue((home / "c11-dsh-lane/app/c11 DEV.app/Contents/Info.plist").exists())
        self.assertTrue((home / "c11-sandbox/agents/dsh/dsh-mock-llm.mjs").exists())
        told = self.calls.read_text()
        for part in ("sandbox_launch_app()", "DSH_EXPECTED=0.9.0-rc.1", "CFBundleIdentifier com.stage11.c11.debug.dsh-lane"):
            self.assertIn(part, told)
        self.assertNotIn("__", "".join(line for line in told.splitlines() if "GUEST_APP" in line or "PlistBuddy" in line))
        # Nothing new: nothing to do.
        self.assertEqual(self.run_lane(), 0)
        self.assertEqual(self.events()[-1]["event"], "unchanged")
        self.assertEqual(len(self.tart("clone")), 1)

    def test_red_opens_one_ticket_then_comments_then_says_green(self):
        os.environ["FAKE_RESULTS"] = RED
        self.assertEqual(self.run_lane(), 1)
        self.assertEqual(self.rows()[-1]["state"], "failure")
        self.assert_no_guest_left()
        create = self.writes()[-1]
        self.assertEqual(create[:2], ["create", f"dsh 0.9.0-rc.1 fails c11's checks (main {TIP[:10]})"])
        self.assertEqual(create[create.index("--tag") + 1], "dsh-lane-red")
        self.assertEqual(create[create.index("--actor") + 1], "agent:c11-dsh-lane")
        body = create[create.index("--description") + 1]
        self.assertIn("resume: a killed dsh resumes :: nothing after 40 s: the resumed session", body)
        self.assertIn("DeepSeek Harness 0.9.0-rc.1, published 20", body)

        self.tickets.write_text(json.dumps({"dsh-lane-red": [{"short_id": "C11-900", "status": "backlog"}]}))
        self.publish("0.9.0-rc.2")
        self.assertEqual(self.run_lane(), 1)
        self.assertEqual(self.writes()[-1][:2], ["comment", "C11-900"])
        self.publish("0.9.0-rc.3")
        os.environ["FAKE_RESULTS"] = GREEN
        self.assertEqual(self.run_lane(), 0)
        self.assertEqual(self.writes()[-1][:2], ["comment", "C11-900"])
        self.assertIn("Green again", self.writes()[-1][2])
        self.assertEqual(len(self.writes()), 3)
        self.assertLessEqual(len(list((self.root / "stage").iterdir())), lane.KEEP_STAGES)

    # ---- waiting its turn

    def test_a_running_guest_defers_it(self):
        self.vms.write_text('{"c11-sandbox-golden": "stopped", "c11-sb-owner": "running"}')
        self.assertEqual(self.run_lane(), 0)
        self.assertEqual(self.events()[-1]["event"], "deferred")
        self.assertIn("c11-sb-owner", self.events()[-1]["reason"])
        self.assertEqual(self.tart("clone") + self.rows(), [])
        self.assertEqual(json.loads(self.vms.read_text())["c11-sb-owner"], "running")

    def test_another_projects_hold_defers_its_guest(self):
        stub = self.t / "reserve"
        stub.mkdir()
        (stub / "hold.json").write_text(json.dumps({"project": "neighbour", "until": time.time() + 600}))
        os.environ.update(RESERVE_STUB=str(stub), C11_BUILD_HOST_RESERVE=str(HERE.parent / "tests/fixtures/reserve_tool.py"))
        self.assertEqual(self.run_lane(), 0)
        wait, deferred = self.events()[-2:]
        self.assertEqual((wait["event"], wait["job"], wait["holder"]), ("reserve-wait", "dsh-lane-guest", "neighbour"))
        self.assertIn("build host: neighbour holds it", deferred["reason"])
        self.assertEqual(self.tart("clone") + self.rows(), [])

    def test_it_waits_for_a_running_guest_to_go(self):
        self.vms.write_text('{"c11-sandbox-golden": "stopped", "c11-sb-owner": "running"}')
        self.patch(lane, "GUEST_WAIT_S", 20)
        self.patch(lane, "GUEST_POLL_S", 0.1)

        def once_it_has_looked():
            end = time.monotonic() + 15
            while not self.tart("list") and time.monotonic() < end:
                time.sleep(0.05)
            time.sleep(0.5)
            self.vms.write_text('{"c11-sandbox-golden": "stopped"}')
        worker = threading.Thread(target=once_it_has_looked)
        worker.start()
        self.addCleanup(worker.join)
        self.assertEqual(self.run_lane(), 0)
        self.assertEqual(self.rows()[-1]["state"], "success")
        self.assertGreater(self.rows()[-1]["guest_wait_seconds"], 0.3)

    def test_the_two_lanes_never_overlap(self):
        (self.t / "sandbox").mkdir()
        with (self.t / "sandbox/host-tests.run.lock").open("a+") as other:
            fcntl.flock(other.fileno(), fcntl.LOCK_EX)
            self.assertEqual(self.run_lane(), 0)
        self.assertEqual(self.events()[-1]["reason"], "the host-app lane is running")
        self.assertEqual(self.tart("clone"), [])
        # And the other way: with this lane's turn taken, the host-app lane's own run() does nothing.
        turn, _ = lane.take_guest_turn(self.ht, self.t / "events")
        said = io.StringIO()
        with contextlib.redirect_stdout(said):
            self.assertEqual(load("host_lane", HERE / "c11-host-tests.py").run(self.t / "other", "main", False, True), 0)
        turn.close()
        self.assertIn("another run holds the lock", said.getvalue())

    def test_low_disk_defers_before_staging_and_again_at_the_clone(self):
        self.free = [49.0]
        self.assertEqual(self.run_lane(), 0)
        self.assertEqual(self.events()[-1]["reason"], "49 GiB free, 50 needed to start a guest")
        self.assertFalse((self.t / "npm.log").exists())
        self.free = [200.0, 200.0, 49.0]  # at the start, at its turn, under the clone lock
        self.assertEqual(self.run_lane(), 0)
        self.assertEqual((self.events()[-1]["reason"], self.events()[-1]["after"]), ("49 GiB free, 50 needed to start a guest", "build"))
        self.assertEqual(self.tart("clone") + self.rows(), [])
        self.assert_no_guest_left()

    def test_the_nightly_window_defers_before_staging_and_again_at_the_clone(self):
        for hours, cloned_after in (([2], None), ([1, 1, 2], "build")):  # at the start, at its turn, under the clone lock
            self.hours = hours
            self.assertEqual(self.run_lane(), 0)
            last = self.events()[-1]
            self.assertEqual((last["event"], last.get("after")), ("deferred", cloned_after))
            self.assertIn("past 2 AM", last["reason"])
            self.assertEqual((self.t / "npm.log").exists(), cloned_after is not None)
        self.assertEqual(self.tart("clone") + self.rows(), [])
        self.assert_no_guest_left()

    def test_a_commit_from_before_the_window_gets_no_guest(self):
        given = lane.load_host_lane

        def older(worktree):
            ht = given(worktree)
            del ht.host_hour
            return ht
        self.patch(lane, "load_host_lane", older)
        self.assertEqual(self.run_lane(), 1)
        self.assertEqual(self.events()[-1]["event"], "prepare-failed")
        self.assertIn("before the guests' nightly window", self.events()[-1]["error"])
        self.assertEqual(self.tart("clone") + self.rows(), [])

    def test_under_40_gib_with_the_guest_up_defers_and_takes_it_down(self):
        for free, copied in (([200.0, 200.0, 50.0, 39.0], False), ([200.0, 200.0, 50.0, 40.0, 39.0], True)):
            self.calls.write_text("")
            self.free = free  # start, turn, clone, before the copy, before the checks
            self.assertEqual(self.run_lane(), 0, self.out.getvalue())
            last = self.events()[-1]
            self.assertEqual((last["event"], last["reason"]),
                             ("deferred", "only 39 GiB free with the guest up, under 40"))
            self.assertEqual(len(self.tart("clone")), 1)
            self.assertEqual((self.guest / "home/c11-dsh-lane/dsh").exists(), copied)
            self.assertNotIn("dsh-guest-checks.py", self.calls.read_text())
            self.assertEqual(self.rows(), [])
            self.assert_no_guest_left()

    def test_a_killed_runs_guest_goes_even_when_the_disk_is_low(self):
        vm = "c11-ht-dsh-gone"
        self.vms.write_text(json.dumps({"c11-sandbox-golden": "stopped", vm: "running"}))
        owned = self.t / "sandbox/host-tests/owned"
        owned.mkdir(parents=True)
        (owned / f"{vm}.json").write_text(json.dumps({"vm": vm, "root": str(self.root), "pid": 2 ** 22 + 1, "lane": "gone"}))
        self.free = [49.0]
        self.assertEqual(self.run_lane(), 0)
        self.assertEqual(self.events()[-1]["reason"], "49 GiB free, 50 needed to start a guest")
        self.assert_no_guest_left()

    def test_a_stop_while_staging_ends_npm_and_leaves_no_stage(self):
        npm = self.t / "npm.pid"
        os.environ["FAKE_NPM_HANGS"] = str(npm)

        def when_started():
            end = time.monotonic() + 15
            while not (npm.exists() and npm.read_text().strip()) and time.monotonic() < end:
                time.sleep(0.05)
            os.kill(os.getpid(), signal.SIGTERM)
        worker = threading.Thread(target=when_started)
        worker.start()
        self.addCleanup(worker.join)
        self.assertEqual(self.run_lane(), 1)
        self.assertEqual(self.rows()[-1]["state"], "stopped")
        time.sleep(0.3)
        with self.assertRaises(ProcessLookupError):
            os.kill(int(npm.read_text()), 0)
        self.assertEqual([p.name for p in (self.root / "stage").glob("*") if (p / "complete").exists()], [])
        del os.environ["FAKE_NPM_HANGS"]
        self.assertEqual(self.run_lane(), 0)
        self.assertEqual(self.rows()[-1]["state"], "success")

    def during_the_checks(self, act):
        started = self.t / "checks-started"
        os.environ["FAKE_HANG"] = str(started)

        def when_started():
            end = time.monotonic() + 15
            while not started.exists() and time.monotonic() < end:
                time.sleep(0.05)
            if started.exists():
                act()
        worker = threading.Thread(target=when_started)
        worker.start()
        self.addCleanup(worker.join)
        return self.run_lane()

    def test_it_yields_to_an_owner(self):
        def ask():
            vm = next(v for v in json.loads(self.vms.read_text()) if v.startswith("c11-ht-"))
            self.ht.yield_path(vm).parent.mkdir(parents=True, exist_ok=True)
            self.ht.yield_path(vm).write_text("owner\n")
        self.assertEqual(self.during_the_checks(ask), 0)
        self.assertEqual(self.rows()[-1]["state"], "yielded")
        self.assertEqual(self.writes(), [])
        self.assert_no_guest_left()
        self.assertEqual(lane.decide(self.ht, self.rows(), "0.9.0-rc.1", TIP, [], False, time.time()), "run")

    def test_a_stop_takes_the_guest_down(self):
        self.assertEqual(self.during_the_checks(lambda: os.kill(os.getpid(), signal.SIGTERM)), 1)
        self.assertEqual(self.rows()[-1]["state"], "stopped")
        self.assert_no_guest_left()

    def test_a_guest_that_never_answers_is_taken_down_and_is_not_red(self):
        os.environ["FAKE_NO_IP"] = "1"
        self.patch(lane, "GUEST_TIMEOUT_S", 3)
        self.assertEqual(self.run_lane(), 1)
        self.assertEqual(self.rows()[-1]["state"], "error")
        self.assertEqual(self.writes(), [])
        self.assert_no_guest_left()

    # ---- red, or only unable to run

    def test_a_dsh_that_refuses_the_guests_node_is_red_without_a_guest(self):
        os.environ["FAKE_NODE_REFUSES"] = "1"
        self.assertEqual(self.run_lane(), 1)
        self.assertEqual(self.rows()[-1]["state"], "failure")
        self.assertIn("does not accept", self.rows()[-1]["failures"][0])
        self.assertEqual(self.tart("clone"), [])

    def test_the_third_run_it_could_not_do_reaches_the_board(self):
        os.environ["FAKE_BUILD_FAILS"] = "1"
        for _ in range(4):
            self.run_lane()
        self.assertEqual([r["state"] for r in self.rows()], ["error"] * 3)
        self.assertEqual(self.events()[-1]["event"], "infra-capped")
        self.assertEqual(len(self.writes()), 1)
        self.assertIn("dsh-lane-infra", self.writes()[0])

    def test_a_dry_run_writes_nothing_to_the_board(self):
        os.environ["FAKE_RESULTS"] = RED
        self.run_lane("--dry-run")
        self.assertEqual(self.board.read_text(), "")
        self.assertEqual(self.ht.last_terminal(self.rows()), None)


class Decisions(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ht = lane.load_host_lane(HERE.parent)

    def test_newest_is_the_last_published_and_not_withdrawn(self):
        document = {"versions": {"0.3.0-rc.4": {}, "0.2.9": {}, "0.4.0": {"deprecated": "no"}, "next;rm": {}},
                    "time": {"created": "2027-01-01T00:00:00.000Z", "0.3.0-rc.4": "2026-12-17T12:17:16.542Z",
                             "0.2.9": "2026-12-01T00:00:00.000Z", "0.4.0": "2026-12-20T00:00:00.000Z", "next;rm": "2026-12-21T00:00:00.000Z"}}
        self.assertEqual(lane.newest_release(document)[0], "0.3.0-rc.4")
        with self.assertRaises(ValueError):
            lane.newest_release({"versions": {}})

    def test_when_a_tested_release_is_tested_again(self):
        def last(state, hours):
            return [{"dsh": "1.0.0", "tip": TIP, "state": state, "finished": "2026-12-20T00:00:00+00:00"}], 1797724800 + hours * 3600
        for state, hours, dsh, tip, changed, want in (
                ("success", 0, "1.0.0", TIP, [], "unchanged"), ("success", 0, "1.0.1", TIP, [], "run"),
                ("success", 1, "1.0.0", TIP2, ["Sources/X.swift"], "not-yet"), ("success", 25, "1.0.0", TIP2, ["Sources/X.swift"], "run"),
                ("success", 25, "1.0.0", TIP2, ["docs/x.md"], "docs-only"),
                ("failure", 1, "1.0.0", TIP2, ["Sources/X.swift"], "not-yet"), ("failure", 7, "1.0.0", TIP2, None, "run")):
            records, now = last(state, hours)
            self.assertEqual(lane.decide(self.ht, records, dsh, tip, changed, False, now), want, (state, hours, dsh, tip))

    def test_results_without_an_end_are_never_a_verdict(self):
        rows = [{"check": "a", "ok": True}]
        self.assertEqual(lane.verdict(rows)[0], "error")
        self.assertEqual(lane.verdict([{"done": True}])[0], "error")
        self.assertEqual(lane.verdict(rows + [{"done": True}])[0], "success")
        self.assertEqual(lane.verdict([{"check": "a", "ok": False}, {"done": True}])[0], "failure")


class GuestChecks(unittest.TestCase):
    """The check runner, with checks of this test's own."""

    def test_results_second_tries_and_time_limits(self):
        tries = []

        def flaky():
            tries.append(1)
            checks.expect("the second try", len(tries) > 1)
        mine = [("fine", "it works", 5, lambda: None), ("flaky", "twice", 5, flaky),
                ("broken", "no", 5, lambda: {}["missing"]), ("slow", "late", 1, lambda: time.sleep(10)),
                ("three", "no", 5, lambda: checks.expect("x", False)), ("four", "no", 5, lambda: checks.expect("x", False)),
                ("last", "left out", 5, lambda: None)]
        saved = checks.CHECKS, checks.APP, checks.SOCK, checks.WORK, checks.BRIEFS
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "results.jsonl"
            checks.CHECKS, checks.APP, checks.SOCK, checks.WORK, checks.BRIEFS = mine, "/app", "/sock", tmp + "/w", tmp + "/b"
            try:
                with contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(checks.main(["--results", str(path)]), 1)
            finally:
                checks.CHECKS, checks.APP, checks.SOCK, checks.WORK, checks.BRIEFS = saved
            rows = [json.loads(line) for line in path.read_text().splitlines()]
        self.assertEqual([(r["check"], r["ok"]) for r in rows[:-1]], [("fine", True), ("flaky", True), ("broken", False), ("slow", False), ("three", False), ("four", False)])
        self.assertIn("the second try", rows[1]["first_try"])
        self.assertIn("KeyError", rows[2]["reason"])
        self.assertIn("passed its 1 s", rows[3]["reason"])
        self.assertEqual(lane.verdict(rows)[:2], ("failure", "4 of 6 checks failed; left out: last"))

    def test_only_the_panels_own_rings_count(self):
        own, other = "14E9C72F-50B7-42FD-9E5E-EA3A49A5B8BE", "31575d3b-a82a-44ec-83ee-22482b4af5c3"
        with tempfile.TemporaryDirectory() as tmp:
            log = pathlib.Path(tmp, "Library/Application Support/c11-dev/x/mailboxes/_dispatch.log")
            log.parent.mkdir(parents=True)

            def ring(panel, route, reason):
                with open(log, "a") as f:
                    f.write(json.dumps({"event": "handler", "outcome": "doorbell", "reason": reason, "recipient_panel": panel.lower(), "route": route}) + "\n")

            ring(own, "dsh_plugin", "submitted")  # before this mail
            with unittest.mock.patch.multiple(checks, HOME=tmp, c=lambda *a, **k: None, shell=lambda *a: None,
                                              row=lambda panel: {"panel_id": own}), contextlib.redirect_stdout(io.StringIO()):
                rings = checks.mailed("panel:6", "BODY")
                ring(other, "dsh_plugin", "started")
                ring(other, "dsh_plugin", "submitted")
                self.assertEqual(rings(), [], "another panel's ring")
                ring(own, "typed", "started")
                ring(own, "typed", "submitted")
                self.assertEqual(rings(), [("typed", "submitted")])

    def test_every_check_says_what_it_proves(self):
        self.assertGreaterEqual(len(checks.CHECKS), 14)
        for name, proves, seconds, _ in checks.CHECKS:
            self.assertTrue(proves and 0 < seconds <= 300, name)
        # The slowest red run, with its failures tried twice, still ends inside the guest's time (five
        # minutes of it for boot and copy): past that it would count as a lane fault, not as red.
        limits = sorted((seconds for _, _, seconds, _ in checks.CHECKS), reverse=True)
        self.assertLessEqual(sum(limits) + sum(limits[:checks.ENOUGH]), lane.GUEST_TIMEOUT_S - 300)


def in_parallel(workers=4):
    """Each run of the lane waits on real processes, so the tests share the wait between a few of them."""
    names = [t.id().split(".", 1)[1] for suite in unittest.defaultTestLoader.loadTestsFromModule(sys.modules["__main__"]) for t in suite]
    shards = [subprocess.Popen([sys.executable, __file__, *names[i::workers]], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
              for i in range(workers)]
    for shard in shards:
        print(shard.communicate(timeout=60)[0], end="")
    return max(shard.returncode for shard in shards)


if __name__ == "__main__":
    if len(sys.argv) == 1:
        sys.exit(in_parallel())
    unittest.main()
