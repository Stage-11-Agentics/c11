#!/usr/bin/env python3
"""sandbox-up picks a serial slot, then clones that slot's image.

Runs scripts/sandbox-up.sh against a stand-in tart (C11_SANDBOX_TART_BIN) under a
throwaway HOME, so no VM, real ~/.c11-sandbox state or real tart is touched. The fake
`tart set` fails, so each run stops right after its clone; the clone call and the
run's golden/image records are what is checked.
"""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parents[1]
SANDBOX_UP = REPO / "scripts" / "sandbox-up.sh"

FAKE_TART = r'''#!/usr/bin/env python3
import json, os, sys
state = os.environ["FAKE_TART_STATE"]
with open(state) as f:
    vms = json.load(f)
calls = os.environ["FAKE_TART_CALLS"]
with open(calls, "a") as f:
    f.write(json.dumps(sys.argv[1:]) + "\n")
def save():
    with open(state, "w") as f:
        json.dump(vms, f)
cmd = sys.argv[1] if len(sys.argv) > 1 else ""
if cmd == "list":
    print("Source Name Disk Size Accessed State")
    for name, st in vms.items():
        print(f"local {name} 50 32 now {st}")
elif cmd == "clone":
    src, dst = sys.argv[2], sys.argv[3]
    if src not in vms:
        sys.exit(f"no such vm {src}")
    vms[dst] = "stopped"; save()
elif cmd == "set":
    sys.exit(1)  # stop the run right after the clone
elif cmd == "delete":
    vms.pop(sys.argv[2], None); save()
elif cmd == "stop":
    pass
else:
    sys.exit(f"fake tart: unsupported {cmd}")
'''

C11_A, C11_B = "c11-sandbox-golden", "c11-sandbox-golden-b"
H_A, H_B = "c11h-sandbox-golden", "c11h-sandbox-golden-b"


class SandboxImageSelect(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = pathlib.Path(self.tmp.name)
        self.home = t / "home"
        (self.home / ".ssh").mkdir(parents=True)
        (self.home / ".ssh" / "c11-sandbox").write_text("not a key\n")
        self.root = self.home / ".c11-sandbox"
        self.tart = t / "tart"
        self.tart.write_text(FAKE_TART)
        self.tart.chmod(0o755)
        self.state = t / "vms.json"
        self.calls = t / "calls.jsonl"
        self.calls.write_text("")
        app = t / "Probe.app" / "Contents"
        app.mkdir(parents=True)
        (app / "Info.plist").write_text("<plist/>\n")
        self.app = t / "Probe.app"
        self.host = "200,12"  # the stand-in host's free GiB and hour

    def tearDown(self):
        self.tmp.cleanup()

    def vms(self, **vms):
        self.state.write_text(json.dumps(vms))

    def record(self, run_id, name, value):
        d = self.root / "runs" / run_id
        d.mkdir(parents=True, exist_ok=True)
        (d / name).write_text(value + "\n")

    def run_up(self, run_id, *extra, images=False):
        env = {k: v for k, v in os.environ.items() if not k.startswith(("C11_", "CMUX_"))}
        env.update(HOME=str(self.home), C11_SANDBOX_HOST="local", C11_SANDBOX_TART_BIN=str(self.tart),
                   FAKE_TART_STATE=str(self.state), FAKE_TART_CALLS=str(self.calls),
                   C11_SANDBOX_TEST_STATE=self.host)
        if images:
            env.update(C11_SANDBOX_IMAGE=H_A, C11_SANDBOX_IMAGE_B=H_B)
        return subprocess.run([str(SANDBOX_UP), *([run_id, str(self.app)] if run_id else []), *extra], env=env,
                              capture_output=True, text=True, timeout=120)

    def clones(self):
        return [c[1:] for c in map(json.loads, self.calls.read_text().splitlines()) if c[0] == "clone"]

    def recorded(self, run_id, name):
        return (self.root / "runs" / run_id / name).read_text().strip()

    def test_default_clones_the_golden(self):
        self.vms(**{C11_A: "stopped", C11_B: "stopped"})
        self.run_up("t1")
        self.assertEqual(self.clones(), [[C11_A, "c11-sb-t1"]])
        self.assertEqual(self.recorded("t1", "golden"), C11_A)
        self.assertEqual(self.recorded("t1", "image"), C11_A)

    def test_image_clones_the_image_and_records_the_slot(self):
        self.vms(**{C11_A: "stopped", C11_B: "stopped", H_A: "stopped", H_B: "stopped"})
        self.run_up("t2", images=True)
        self.assertEqual(self.clones(), [[H_A, "c11-sb-t2"]])
        # c11's own scripts read this record to keep serials apart: it must stay the c11 slot.
        self.assertEqual(self.recorded("t2", "golden"), C11_A)
        self.assertEqual(self.recorded("t2", "image"), H_A)

    def test_second_guest_takes_slot_b_image_when_c11_holds_slot_a(self):
        # A c11 guest (recorded the way c11's unchanged sandbox-up records it) holds serial A.
        self.vms(**{C11_A: "stopped", C11_B: "stopped", H_A: "stopped", H_B: "stopped",
                    "c11-sb-c11-other": "running"})
        self.record("c11-other", "golden", C11_A)
        self.run_up("t3", "--allow-second", images=True)
        self.assertEqual(self.clones(), [[H_B, "c11-sb-t3"]])
        self.assertEqual(self.recorded("t3", "golden"), C11_B)
        self.assertEqual(self.recorded("t3", "image"), H_B)

    def test_c11_guest_holding_slot_a_sends_the_next_one_to_b(self):
        # An earlier c11 guest cloned from the A image: its record says serial A.
        self.vms(**{C11_A: "stopped", C11_B: "stopped", H_A: "stopped", H_B: "stopped",
                    "c11-sb-t4a": "running"})
        self.record("t4a", "golden", C11_A)
        self.record("t4a", "image", H_A)
        self.run_up("t4", "--allow-second")  # a c11-style run with no image vars
        self.assertEqual(self.clones(), [[C11_B, "c11-sb-t4"]])

    # ---- the floors and the nightly window (scripts/guest_floors.py)

    ONE, TWO = {C11_A: "stopped", C11_B: "stopped"}, {C11_A: "stopped", C11_B: "stopped", "c11-sb-other": "running"}

    def test_no_guest_below_its_floor_or_in_the_window(self):
        cases = [("49.9,12", self.ONE, "49 GiB free, 50 needed"), ("50,12", self.ONE, None), ("59,12", self.TWO, "59 GiB free, 60 needed"),
                 ("60,12", self.TWO, None), ("200,1", self.ONE, None), ("200,2", self.ONE, "past 2 AM"), ("200,5", self.ONE, "past 5 AM"),
                 ("200,6", self.ONE, None)]
        for n, (self.host, vms, refused) in enumerate(cases):
            with self.subTest(host=self.host):
                self.vms(**vms)
                self.calls.write_text("")
                flags = ["--allow-second"] if vms is self.TWO else []
                asked = self.run_up(None, "--check", *flags)
                self.assertEqual((asked.returncode, len(asked.stdout.splitlines())), (1 if refused else 0, 1), asked.stderr)
                self.assertEqual(self.clones(), [])
                r = self.run_up(f"f{n}", *flags)
                self.assertEqual(len(self.clones()), 0 if refused else 1)
                if refused:
                    self.assertIn(refused, asked.stdout)
                    self.assertIn(refused, r.stderr)
                    self.assertIn('--ignore-floors "<reason>"', r.stderr)
                    # That line is the host script's own cleanup: reaching it means the app was uploaded first.
                    self.assertNotIn("bringing the failed clone down", r.stderr)

    def test_the_check_touches_nothing(self):
        self.vms(**self.ONE)
        self.assertEqual(self.run_up(None, "--check").returncode, 0)
        self.assertFalse(self.root.exists())
        self.assertEqual(self.run_up("named", "--check").returncode, 0)  # a whole start command with --check asks too
        self.assertFalse(self.root.exists())
        self.assertEqual({c[0] for c in map(json.loads, self.calls.read_text().splitlines())}, {"list"})

    def test_a_host_that_gives_no_answer_gets_no_guest(self):
        self.vms(**self.ONE)
        self.host = "nonsense"
        self.assertEqual(self.run_up(None, "--check").returncode, 2)
        r = self.run_up("g1", "--ignore-floors", "even so")
        self.assertIn("so no guest starts", r.stderr)
        self.assertEqual(self.clones(), [])

    def test_the_override_needs_a_reason_and_leaves_it_in_the_runs_record(self):
        self.vms(**self.ONE)
        self.host = "41,3"
        for bad in (["--ignore-floors"], ["--ignore-floors", ""], ["--ignore-floors", "  "], ["--ignore-floors="],
                    ["--ignore-floors", "--allow-second"]):
            r = self.run_up("h1", *bad)
            self.assertIn("--ignore-floors needs a reason", r.stderr, bad)
            self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.clones(), [])
        why = "Atin's go: the cut can't wait $(x)"
        r = self.run_up("h1", "--ignore-floors", why)
        self.assertEqual(len(self.clones()), 1)
        self.assertIn(f"allowed by --ignore-floors ({why}), over: it is past 3 AM", r.stderr)
        self.assertIn("41 GiB free, 50 needed", r.stderr)
        self.assertEqual(self.recorded("h1", "floors_ignored"), why)
        self.host = "200,12"
        self.vms(**self.ONE)
        self.run_up("h1")  # the same run id again, within the rules
        self.assertEqual(len(self.clones()), 2)
        self.assertFalse((self.root / "runs/h1/floors_ignored").exists())

    def test_the_floors_are_asked_again_under_the_clone_lock(self):
        # The preflight sees room; by the clone another guest is up and the second floor is not met.
        self.vms(**self.ONE)
        self.host = "55,12"
        self.tart.write_text(FAKE_TART.replace('if cmd == "list":', 'if cmd == "list":\n'
                             '    if os.path.isdir(os.environ["HOME"] + "/.c11-sandbox/clone.lock"): vms["c11-sb-late"] = "running"'))
        r = self.run_up("k1", "--allow-second")
        self.assertIn("55 GiB free, 60 needed for a second guest", r.stderr)
        self.assertEqual(self.clones(), [])

    def test_the_stand_in_state_needs_a_stand_in_tart(self):
        script = 'source "$1"; sandbox_host_floors | tail -n 1'
        for tart, seen in (("", False), ("/x/tart", True)):
            out = subprocess.run(["/bin/bash", "-c", script, "_", str(REPO / "scripts/sandbox-common.sh")], capture_output=True, text=True,
                                 env={"PATH": os.environ["PATH"], "C11_SANDBOX_TART_BIN": tart, "C11_SANDBOX_TEST_STATE": "200,12"})
            self.assertIn("guest_floor_check()", out.stdout)
            self.assertEqual("--state" in out.stdout, seen)

    def test_an_image_build_keeps_the_same_rules(self):
        self.vms(**self.ONE)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("C11_", "CMUX_"))}
        for self.host, flags, seen in (("200,4", [], "past 4 AM"), ("49,12", ["--min-free-gb", "1"], "49 GiB free, 50 needed"),
                                       ("200,4", ["--ignore-floors", ""], "needs a reason")):
            env.update(HOME=str(self.home), C11_SANDBOX_HOST="local", C11_SANDBOX_TART_BIN=str(self.tart), C11_IMAGE_A="c11-image-test",
                       FAKE_TART_STATE=str(self.state), FAKE_TART_CALLS=str(self.calls), C11_SANDBOX_TEST_STATE=self.host)
            r = subprocess.run([str(REPO / "scripts/c11-guest-image.sh"), "build", "a", *flags], env=env, capture_output=True, text=True, timeout=60)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn(seen, r.stderr)
        self.assertEqual(self.clones(), [])

    def up(self, *args):
        """sandbox-up with exactly these arguments (run_up always names a local app)."""
        app, self.app = self.app, args[1]
        try:
            return self.run_up(args[0], *args[2:])
        finally:
            self.app = app

    def test_an_app_already_on_the_host_or_none_at_all(self):
        self.vms(**{C11_A: "stopped", C11_B: "stopped"})
        r = self.up("t6", "--host-app", str(self.home / "missing.app"))
        self.assertIn("not an app bundle on the Tart host", r.stderr)
        r = self.up("t7", "--no-app", "--agents", "claude")
        self.assertIn("--agents needs an app", r.stderr)
        r = self.up("t8", "--no-app", str(self.app))
        self.assertIn("unexpected argument", r.stderr)
        self.assertEqual(self.clones(), [])
        self.up("t9", "--no-app")
        self.up("t10", "--host-app", str(self.app))
        self.assertEqual(self.clones(), [[C11_A, "c11-sb-t9"], [C11_A, "c11-sb-t10"]])

    def test_missing_image_fails_before_any_clone(self):
        self.vms(**{C11_A: "stopped", C11_B: "stopped", H_B: "stopped"})
        r = self.run_up("t5", images=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn(f"golden image {H_A} is missing", r.stderr)
        self.assertEqual(self.clones(), [])

    def test_running_image_fails_before_any_clone(self):
        self.vms(**{C11_A: "stopped", C11_B: "stopped", H_A: "running", H_B: "stopped"})
        r = self.run_up("t6", images=True)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn(f"{H_A} is running", r.stderr)
        self.assertEqual(self.clones(), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
